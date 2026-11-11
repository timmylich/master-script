-- encoding: CP1251 (MoonLoader и чат SA-MP - CP1251). Файл держать в CP1251.
--[[
	sfrp.lua (master-script) - клиентская часть расширений сервера San Fierro RolePlay для SA:MP 0.3.7.

	Требует MoonLoader + SAMPFUNCS; для тонировки - moonloader/lib/MoonAdditions.dll
	(THE-FYP/MoonAdditions, MIT; лежит в lib/ рядом со скриптом). Протокол описан в README.md (пакет 251).
	Скрипт ничего не включает сам: после входа он один раз представляется серверу и
	пользуется только тем, что сервер подтвердил в ответе. На чужих серверах ответа нет -
	скрипт молчит.

	Клиенту сервер не доверяет (исходник открыт): всё, что влияет на других игроков,
	проверяется на сервере. Здесь только отображение и применение серверных данных.

	Смещения памяти - GTA SA 1.0 US (tHandlingData 0xE0, сверено с gta-reversed).
]]

script_name("master-script")
script_author("San Fierro RolePlay")
-- Через 30 с после запуска скрипт сверяет её с version.txt на GitHub; менять вместе с ним
local VERSION = "1.0.0"
local VERSION_URL = "https://raw.githubusercontent.com/timmylich/master-script/main/version.txt"
local DOWNLOAD_SITE = "dl.sf-rp.com"
local VERSION_CHECK_DELAY = 30.0

script_version(VERSION)
script_description("Server-driven client features: typing icon, shot tracers, per-vehicle handling, window tint")

local ffi = require("ffi")
local memory = require("memory")
local dlstatus = require("moonloader").download_status

ffi.cdef[[
	typedef struct {
		void*         BaseAddress;
		void*         AllocationBase;
		unsigned long AllocationProtect;
		size_t        RegionSize;
		unsigned long State;
		unsigned long Protect;
		unsigned long Type;
	} MS_MBI;

	void* VirtualAlloc(void* lpAddress, size_t dwSize, unsigned long flAllocationType, unsigned long flProtect);
	size_t VirtualQuery(const void* lpAddress, MS_MBI* lpBuffer, size_t dwLength);

	typedef struct { float x, y, z; } MS_V3;
	typedef struct { uint16_t v[3]; uint16_t mat; } MS_TRI;
]]

local mad                       -- MoonAdditions; nil - тонировки нет (в main)

------------------------------------------------------------------------------------------
-- Протокол: [u8 251][u32 id][...]
------------------------------------------------------------------------------------------

local PACKET_ID = 251
local PROTO_VERSION = 2
local PLATFORM_PC = 0

local ID_HELLO = 1000           -- c->s: u16 proto, u32 features, u8 platform, u32 version; s->c: u16 proto, u32 features
local ID_TYPING = 1001          -- c->s: u8 state; s->c: u16 playerid, u8 state
-- 1002 занят старым протоколом (трассера включал сервер), не использовать
local ID_HANDLING_SET = 1003    -- s->c: u16 vehicleid, u8 count, count x (u8 field, float value)
local ID_HANDLING_RESET = 1004  -- s->c: u16 vehicleid
local ID_TINT = 1005            -- s->c: u16 vehicleid, u8 level (0 - нет, 1..4 - 25/50/75/100%)

local F_TYPING = 1
local F_TRACERS = 2
local F_HANDLING = 4
local F_TINT = 8

-- Без MoonAdditions тонировку не заявляем: сервер покажет игроку окно "как установить"
local function features()
	return F_TYPING + F_TRACERS + F_HANDLING + (mad and F_TINT or 0)
end

-- "1.2.3" -> 1002003
local function versionCode(s)
	local a, b, c = s:match("^(%d+)%.(%d+)%.(%d+)$")
	return tonumber(a) * 1000000 + tonumber(b) * 1000 + tonumber(c)
end
assert(versionCode("1.2.3") == 1002003)

-- RakNet (SA-MP): HIGH_PRIORITY = 1, RELIABLE_ORDERED = 9
local PRIORITY_HIGH = 1
local RELIABLE_ORDERED = 9

local PACKET_DISCONNECTION_NOTIFICATION = 32
local PACKET_CONNECTION_LOST = 33
local PACKET_CONNECTION_BANNED = 36
local PACKET_BULLET_SYNC = 206
local RPC_SERVER_QUIT = 138
local RPC_WORLD_PLAYER_REMOVE = 163
local RPC_WORLD_VEHICLE_REMOVE = 165

local serverFeatures = 0        -- что подтвердил сервер; 0 - сервер без поддержки

local function has(feature)
	return bit.band(serverFeatures, feature) ~= 0
end

local function send(id, writer)
	local bs = raknetNewBitStream()
	raknetBitStreamWriteInt8(bs, PACKET_ID)
	raknetBitStreamWriteInt32(bs, id)
	if writer then
		writer(bs)
	end
	raknetSendBitStreamEx(bs, PRIORITY_HIGH, RELIABLE_ORDERED, 0)
	raknetDeleteBitStream(bs)
end

local function sendHello()
	send(ID_HELLO, function(bs)
		raknetBitStreamWriteInt16(bs, PROTO_VERSION)
		raknetBitStreamWriteInt32(bs, features())
		raknetBitStreamWriteInt8(bs, PLATFORM_PC)
		raknetBitStreamWriteInt32(bs, versionCode(VERSION))
	end)
end

------------------------------------------------------------------------------------------
-- Иконка "печатает"
------------------------------------------------------------------------------------------

local TYPING_DISTANCE = 30.0

local typing = {}               -- [playerid] = true
local sentTyping = false

-- CPed::GetBonePosition(RwV3d& out, int bone, bool updateSkin); кость 8 - от неё SA-MP ставит ник
local getBonePosition = ffi.cast("void (__thiscall*)(void*, float*, int, bool)", 0x5E4280)
local bonePos = ffi.new("float[3]")

-- Значок 15x10; right - правый край, cy - середина по высоте
local function drawKeyboard(right, cy)
	local w, h = 15, 10
	local l, t = right - w, cy - h / 2

	renderDrawBox(l - 1, t - 1, w + 2, h + 2, 0xFF000000)
	renderDrawBox(l, t, w, h, 0xFFE0E0E0)
	for row = 0, 1 do
		for i = 0, 4 do
			renderDrawBox(l + 1 + i * 3, t + 1 + row * 3, 2, 2, 0xFF202020)
		end
	end
	renderDrawBox(l + 4, t + 7, 7, 2, 0xFF202020)
end

local function updateTyping()
	local state = has(F_TYPING) and sampIsChatInputActive()
	if state ~= sentTyping then
		sentTyping = state
		send(ID_TYPING, function(bs)
			raknetBitStreamWriteInt8(bs, state and 1 or 0)
		end)
	end
end

local function drawTyping()
	if next(typing) == nil then
		return
	end

	local cx, cy, cz = getActiveCameraCoordinates()

	for id in pairs(typing) do
		local ok, ped = sampGetCharHandleBySampPlayerId(id)
		if ok and doesCharExist(ped) and isCharOnScreen(ped) then
			getBonePosition(ffi.cast("void*", getCharPointer(ped)), bonePos, 8, true)
			local x, y, z = bonePos[0], bonePos[1], bonePos[2]
			local dist = getDistanceBetweenCoords3d(cx, cy, cz, x, y, z)

			-- Точка ника SA-MP (CPlayerTags, samp.dll 0.3.7): кость 8 + 0.2 + dist * 0.0475
			z = z + 0.2 + dist * 0.0475
			if dist < TYPING_DISTANCE and isPointOnScreen(x, y, z, 0.0)
				and isLineOfSightClear(cx, cy, cz, x, y, z, true, false, false, true, false) then
				local sx, sy = convert3DCoordsToScreen(x, y, z)
				-- Полоска здоровья SA-MP: от x-20 до x+21, от y+18 до y+24. Значок - слева от неё
				drawKeyboard(math.floor(sx) - 23, math.floor(sy) + 21)
			end
		end
	end
end

------------------------------------------------------------------------------------------
-- Трассера выстрелов: локальная команда /tracers, если сервер подтвердил возможность.
-- Команда до сервера не доходит; сервер на /tracers показывает окно "установите скрипт".
------------------------------------------------------------------------------------------

local TRACER_LIFETIME = 30.0
local TRACER_MAX = 300
-- bullet sync hitType: 0 - мимо, 1 - игрок, 2 - транспорт, 3 - объект, 4 - объект игрока
local TRACER_COLORS = { [0] = 0xFFFFFFFF, [1] = 0xFFFF3030, [2] = 0xFF3080FF, [3] = 0xFFFFD030, [4] = 0xFFFFD030 }
local TRACER_TEXT = 0xFFFFFFFF

local tracersEnabled = false
local tracers = {}
local tracerFont                -- создаётся в main

local function playerLabel(id)
	if id and sampIsPlayerConnected(id) then
		return string.format("%s (%d)", sampGetPlayerNickname(id), id)
	end
	return nil
end

-- bullet sync: u8 hitType, u16 hitId, float origin[3], float target[3], float center[3], u8 weapon.
-- Подписи считаются сразу: игрок может выйти, машина - уехать из стрима
local function readBullet(bs, shooterId)
	local hitType = raknetBitStreamReadInt8(bs)
	local hitId = raknetBitStreamReadInt16(bs)

	local v = {}
	for i = 1, 6 do
		v[i] = raknetBitStreamReadFloat(bs)
		if v[i] ~= v[i] or math.abs(v[i]) > 20000.0 then
			return
		end
	end

	if #tracers >= TRACER_MAX then
		table.remove(tracers, 1)
	end
	v.color = TRACER_COLORS[hitType] or TRACER_COLORS[0]
	v.expire = localClock() + TRACER_LIFETIME
	v.from = playerLabel(shooterId)
	if hitType == 1 then
		v.to = playerLabel(hitId)
	elseif hitType == 2 then
		local ok, car = sampGetCarHandleBySampVehicleId(hitId)
		v.to = ok and doesVehicleExist(car) and string.format("%s [%d]", getNameOfVehicleModel(getCarModel(car)), hitId)
			or string.format("транспорт [%d]", hitId)
	end
	tracers[#tracers + 1] = v
end

local function localPlayerId()
	local ok, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
	return ok and id or nil
end

-- Ближе этой глубины перед камерой точки не проецируются (у игры отсечение ~1.1 м)
local TRACER_NEAR = 1.5

local function drawTracers()
	local now = localClock()

	while tracers[1] and tracers[1].expire < now do
		table.remove(tracers, 1)
	end
	if not tracers[1] then
		return
	end

	-- Глубина точки = проекция на направление взгляда. Отрезок обрезается по плоскости
	-- перед камерой: видно и выстрел, начало или конец которого за кадром / за спиной
	local cx, cy, cz = getActiveCameraCoordinates()
	local px, py, pz = getActiveCameraPointAt()
	local fx, fy, fz = px - cx, py - cy, pz - cz
	local len = math.sqrt(fx * fx + fy * fy + fz * fz)
	if len < 0.001 then
		return
	end
	fx, fy, fz = fx / len, fy / len, fz / len

	for _, v in ipairs(tracers) do
		local d1 = (v[1] - cx) * fx + (v[2] - cy) * fy + (v[3] - cz) * fz
		local d2 = (v[4] - cx) * fx + (v[5] - cy) * fy + (v[6] - cz) * fz
		if d1 >= TRACER_NEAR or d2 >= TRACER_NEAR then
			local ax, ay, az, bx, by, bz = v[1], v[2], v[3], v[4], v[5], v[6]
			if d1 < TRACER_NEAR then
				local t = (TRACER_NEAR - d1) / (d2 - d1)
				ax, ay, az = ax + (bx - ax) * t, ay + (by - ay) * t, az + (bz - az) * t
			elseif d2 < TRACER_NEAR then
				local t = (TRACER_NEAR - d2) / (d1 - d2)
				bx, by, bz = bx + (ax - bx) * t, by + (ay - by) * t, bz + (az - bz) * t
			end
			local x1, y1 = convert3DCoordsToScreen(ax, ay, az)
			local x2, y2 = convert3DCoordsToScreen(bx, by, bz)
			renderDrawLine(x1, y1, x2, y2, 1.5, v.color)
			if d1 >= TRACER_NEAR and v.from then
				renderFontDrawText(tracerFont, v.from, x1 + 4, y1 - 14, TRACER_TEXT)
			end
			if d2 >= TRACER_NEAR then
				renderDrawBox(x2 - 2, y2 - 2, 4, 4, v.color)
				if v.to then
					renderFontDrawText(tracerFont, "> " .. v.to, x2 + 4, y2 + 2, v.color)
				end
			end
		end
	end
end

------------------------------------------------------------------------------------------
-- Handling отдельной машины
--
-- Машине выдаётся собственная копия её handling, исходный handling модели не меняется.
-- Память самой машины не пишется - только указатель m_pHandlingData.
------------------------------------------------------------------------------------------

local CVEHICLE_HANDLING = 0x384         -- tHandlingData* m_pHandlingData
local HANDLING_SIZE = 0xE0
local H_GEARS = 0x2C                    -- 6 x {m_fMaxVelocity, m_fChangeUpVelocity, m_fChangeDownVelocity}
local H_ENGINE_ACCEL = 0x7C
local H_MAX_GEAR_VEL = 0x84
local H_MIN_GEAR_VEL = 0x8C
local H_BRAKE_DECEL = 0x94
local H_SUSP_FORCE = 0xAC
local H_SUSP_UPPER = 0xB8
local H_SUSP_LOWER = 0xBC

-- Поля протокола. Значение - множитель к исходному, кроме клиренса (метры, со знаком)
local FIELD_MAX_VELOCITY = 1
local FIELD_CLEARANCE = 2
local FIELD_OFFSETS = {
	[3] = H_ENGINE_ACCEL,               -- m_fEngineAcceleration
	[4] = H_BRAKE_DECEL,                -- m_fBrakeDeceleration
	[5] = 0x98,                         -- m_fBrakeBias
	[6] = 0x28,                         -- m_fTractionMultiplier
	[7] = 0xA4,                         -- m_fTractionLoss
	[8] = 0xA8,                         -- m_fTractionBias
	[9] = 0xA0,                         -- m_fSteeringLock
	[10] = H_SUSP_FORCE,                -- m_fSuspensionForceLevel
	[11] = 0xB0,                        -- m_fSuspensionDampingLevel
}
local MULT_MIN, MULT_MAX = 0.1, 5.0
local CLEARANCE_LIMIT = 0.5

-- Пауза: после сворачивания игра несколько кадров пересоздаёт устройство и догоняет сеть
-- (стрим машин пачкой) - память машин в это время не трогаем
local RESUME_GRACE = 2.0
local GAP_AS_PAUSE = 1.0

local entries = {}      -- [sampVehicleId] = { id, fields, basePtr, appliedPtr, model, dirty, created }
local buffers = {}      -- [sampVehicleId] = адрес копии handling (VirtualAlloc, не освобождается)
local ourBuffers = {}   -- [адрес] = true

local MEM_COMMIT = 0x1000
local MEM_RESERVE = 0x2000
local PAGE_READWRITE = 0x04
local PAGE_GUARD = 0x100
local PAGE_NOACCESS = 0x01
local WRITABLE = 0x04 + 0x08 + 0x40 + 0x80

local mbi = ffi.new("MS_MBI")

local function log(fmt, ...)
	local ok, text = pcall(string.format, fmt, ...)
	print(ok and text or fmt)
end

-- Адрес [address, address+size) закоммичен и доступен для чтения (и записи, если write)
local function isMemoryOk(address, size, write)
	if type(address) ~= "number" or address < 0x10000 or address > 0x7FFE0000 then
		return false
	end

	local cursor = address
	local finish = address + size

	while cursor < finish do
		if ffi.C.VirtualQuery(ffi.cast("const void*", cursor), mbi, ffi.sizeof(mbi)) == 0 then
			return false
		end

		local protect = tonumber(mbi.Protect)
		if tonumber(mbi.State) ~= MEM_COMMIT or protect == 0 or bit.band(protect, PAGE_NOACCESS) ~= 0
			or bit.band(protect, PAGE_GUARD) ~= 0 then
			return false
		end

		if write and bit.band(protect, WRITABLE) == 0 then
			return false
		end

		cursor = tonumber(ffi.cast("uintptr_t", mbi.BaseAddress)) + tonumber(mbi.RegionSize)
	end

	return true
end

-- Пул копий handling: страницы VirtualAlloc, НЕ освобождаются (ни при сбросе, ни при
-- выгрузке скрипта) - машина игры может ссылаться на копию дольше, чем живёт скрипт
local POOL_CHUNK = 0x10000
local poolCursor, poolEnd = 0, 0

local function getBuffer(id)
	local b = buffers[id]
	if b then
		return b
	end

	if poolCursor + HANDLING_SIZE > poolEnd then
		local p = ffi.C.VirtualAlloc(nil, POOL_CHUNK, MEM_COMMIT + MEM_RESERVE, PAGE_READWRITE)
		if p == nil then
			log("VirtualAlloc failed")
			return 0
		end
		poolCursor = tonumber(ffi.cast("uintptr_t", p))
		poolEnd = poolCursor + POOL_CHUNK
	end

	b = poolCursor
	poolCursor = poolCursor + HANDLING_SIZE
	buffers[id] = b
	ourBuffers[b] = true
	return b
end

local function scaleFloat(address, k)
	memory.setfloat(address, memory.getfloat(address) * k)
end

-- Похоже на настоящий tHandlingData: скорость/ускорение/торможение в разумных пределах
local function isHandlingSane(address)
	if not isMemoryOk(address, HANDLING_SIZE, false) then
		return false
	end

	local maxVel = memory.getfloat(address + H_MAX_GEAR_VEL)
	local accel = memory.getfloat(address + H_ENGINE_ACCEL)
	local brake = memory.getfloat(address + H_BRAKE_DECEL)

	return maxVel == maxVel and maxVel > 0.0 and maxVel < 100.0
		and accel == accel and accel > 0.0 and accel < 100.0
		and brake == brake and brake >= 0.0 and brake < 100.0
end

-- Указатель на CVehicle по SA-MP id (0 - нет машины или память недоступна)
local function getVehicle(id)
	local ok, handle = sampGetCarHandleBySampVehicleId(id)
	if not ok or not doesVehicleExist(handle) then
		return 0, 0
	end

	local ptr = getCarPointer(handle)
	if not ptr or ptr == 0 or not isMemoryOk(ptr + CVEHICLE_HANDLING, 4, true) then
		return 0, 0
	end

	return ptr, getCarModel(handle)
end

--[[
	Клиренс через жёсткость подвески. В покое колесо касается земли на расстоянии
	S * (1 - 1/(4F)) от верхней точки хода (S = upper - lower limit, F = force level) - кузов
	на столько же выше. Нужный сдвиг c (м): 1/F' = 1/F - 4c/S. F' ограничен, чтобы машина
	не легла на брюхо и не стала деревянной.
]]
local CLEARANCE_FORCE_MIN = 0.35        -- доля исходной жёсткости
local CLEARANCE_FORCE_MAX = 3.0

local function clearanceForce(handling, clearance)
	local force = memory.getfloat(handling + H_SUSP_FORCE)
	local travel = memory.getfloat(handling + H_SUSP_UPPER) - memory.getfloat(handling + H_SUSP_LOWER)

	if force ~= force or force <= 0.01 or travel ~= travel or travel <= 0.01 then
		return nil
	end

	local inv = 1.0 / force - 4.0 * clearance / travel
	local result = (inv > 0.0) and (1.0 / inv) or force * CLEARANCE_FORCE_MAX

	return math.max(force * CLEARANCE_FORCE_MIN, math.min(force * CLEARANCE_FORCE_MAX, result))
end

-- Своя копия handling машины = исходный handling с применёнными полями
local function rebuildHandling(e, ptr)
	local buf = getBuffer(e.id)
	if buf == 0 then
		return false
	end

	if not isHandlingSane(e.basePtr) then
		log("veh %d: base handling 0x%08X invalid, skip", e.id, e.basePtr or 0)
		e.basePtr = nil
		return false
	end

	memory.copy(buf, e.basePtr, HANDLING_SIZE)

	for field, value in pairs(e.fields) do
		local offset = FIELD_OFFSETS[field]
		if offset then
			scaleFloat(buf + offset, value)
		end
	end

	local vel = e.fields[FIELD_MAX_VELOCITY]
	if vel then
		for i = 0, 17 do
			scaleFloat(buf + H_GEARS + i * 4, vel)
		end
		scaleFloat(buf + H_MAX_GEAR_VEL, vel)
		scaleFloat(buf + H_MIN_GEAR_VEL, vel)
	end

	local clearance = e.fields[FIELD_CLEARANCE]
	if clearance and clearance ~= 0 then
		local force = clearanceForce(buf, clearance)
		if force then
			memory.setfloat(buf + H_SUSP_FORCE, force)
		end
	end

	memory.setuint32(ptr + CVEHICLE_HANDLING, buf)
	return true
end

local function processEntry(id, e)
	local ptr, model = getVehicle(id)

	if ptr == 0 then
		-- Машина ушла из стрима - при следующем стриме сервер пришлёт данные заново
		if e.appliedPtr or os.clock() - e.created > 15.0 then
			entries[id] = nil
		end
		return
	end

	local buf = getBuffer(id)
	if buf == 0 then
		return
	end

	-- Новый объект машины (стрим/респавн, в т.ч. по тому же адресу пула, но другой модели)
	if ptr ~= e.appliedPtr or model ~= e.model then
		e.basePtr = nil
		e.model = model
		e.dirty = true
	end

	local current = memory.getuint32(ptr + CVEHICLE_HANDLING)

	if current ~= buf and not ourBuffers[current] and current ~= 0 then
		e.basePtr = current
		e.dirty = true
	elseif ourBuffers[current] and current ~= buf then
		-- На машине копия другого SA-MP id - исходного handling у нас нет
		return
	end

	if e.dirty and e.basePtr and rebuildHandling(e, ptr) then
		e.dirty = false
	end

	e.appliedPtr = ptr
end

-- Вернуть машине исходный handling
local function restoreEntry(id, e)
	local ptr = getVehicle(id)
	local buf = buffers[id]

	if ptr == 0 or not buf or memory.getuint32(ptr + CVEHICLE_HANDLING) ~= buf then
		return
	end

	if e and e.basePtr and isHandlingSane(e.basePtr) then
		memory.setuint32(ptr + CVEHICLE_HANDLING, e.basePtr)
	else
		log("veh %d: our copy attached, but no valid base handling to restore", id)
	end
end

local function resetEntry(id)
	local e = entries[id]
	entries[id] = nil
	if e then
		restoreEntry(id, e)
	end
end

--[[
	Машину сейчас удалят (стрим-аут, респавн, DestroyVehicle) - возвращаем исходный handling,
	иначе игра при удалении освободит нашу копию как свою память и упадёт.
	Запись остаётся: при респавне processEntry применит её к новой машине; иначе она сама
	уйдёт через 15 с (сервер при стриме пришлёт данные заново).
]]
local function detachVehicle(id)
	local e = entries[id]
	restoreEntry(id, e)

	if e then
		e.appliedPtr = nil
		e.basePtr = nil
		e.model = nil
		e.dirty = true
		e.created = os.clock()
	end
end

local function detachAll()
	for id in pairs(buffers) do
		local ok, err = pcall(detachVehicle, id)
		if not ok then
			log("veh %d: detach error %s", id, tostring(err))
		end
	end
end

------------------------------------------------------------------------------------------
-- Тонировка
--
-- Цвет материала меняет MoonAdditions: material:set_color() действует только на эту
-- машину (MoonAdditions ставит цвет перед её отрисовкой и возвращает после), get_color()
-- вне отрисовки отдаёт исходный цвет. Своих перехватов отрисовки нет - не конфликтуем
-- с модами, которые уже перехватили CRenderer (так было в модпаках).
--
-- Стекло = материал с текстурой vehiclegeneric256, полупрозрачный и серый. Фары
-- (vehiclelights128) и красные стёкла фонарей так не проходят. Но у многих машин
-- (Buffalo, Sentinel, Landstalker...) один материал стекла и на окнах, и на стёклах фар -
-- такой материал целиком не трогаем (только в этой детали: двери и лобовое - отдельные
-- детали со своими материалами). Проверено по всем моделям gta3.img.
------------------------------------------------------------------------------------------

local ATOMIC_WINDOW_OPEN = 0x1000       -- флаг атомика из CVehicle::SetWindowOpenFlag
local TINT_REAPPLY = 0.25               -- с: машина могла пересоздаться, окно - опуститься
local LIGHT_MARGIN = 0.03               -- м: рамка треугольника фары

-- GTA SA 1.0 US: камера (вид от первого лица)
local CAMERA_ACTIVE_CAM = 0xB6F081
local CAMERA_CAMS = 0xB6F19C
local CAM_SIZE = 0x238
local CAM_MODE = 0x0C
local MODE_1STPERSON = 16
local FIRST_PERSON_CAM_DIST = 1.6

local tint = {}                 -- [sampVehicleId] = 1..4
local tinted = {}               -- [carHandle] = { level, at }
local overLightsCache = {}      -- [ключ геометрии] = { [RpMaterial*] = true }

local function textureName(material) -- RpMaterial*
	local tex = ffi.cast("uint32_t*", material)[0]             -- RpMaterial::texture
	if tex == 0 then
		return ""
	end
	return ffi.string(ffi.cast("const char*", tex + 0x10), 32):match("^[^%z]*"):lower() -- RwTexture::name
end

--[[
	Материалы геометрии атомика, у которых хоть один треугольник лежит на треугольнике фары
	(центр внутри его рамки +- LIGHT_MARGIN). RpGeometry (RW 3.6): +0x10 numTriangles,
	+0x14 numVertices, +0x20 materials, +0x24 numMaterials, +0x2C triangles, +0x5C morphTarget
	(+0x14 verts). Геометрия общая у всех машин модели - кэш по ней.
]]
local function glassOverLights(atomic)
	local geo = ffi.cast("uint32_t*", atomic + 0x18)[0]        -- RpAtomic::geometry
	if geo == 0 then
		return {}
	end
	local g = ffi.cast("uint32_t*", geo)
	local numTris, numVerts, matsPtr, numMats, trisPtr, morph = g[4], g[5], g[8], g[9], g[11], g[23]
	local key = string.format("%X:%X:%X:%d", geo, trisPtr, matsPtr, numTris)
	local result = overLightsCache[key]
	if result then
		return result
	end
	result = {}
	overLightsCache[key] = result

	if numTris == 0 or numTris > 65535 or numMats > 64 or trisPtr == 0 or matsPtr == 0 or morph == 0 then
		return result
	end
	local vertsPtr = ffi.cast("uint32_t*", morph + 0x14)[0]
	if vertsPtr == 0 then
		return result
	end

	local mats = ffi.cast("uint32_t*", matsPtr)
	local isLight = {}
	for i = 0, numMats - 1 do
		isLight[i] = mats[i] ~= 0 and textureName(mats[i]):find("light", 1, true) ~= nil
	end

	local tris = ffi.cast("MS_TRI*", trisPtr)
	local verts = ffi.cast("MS_V3*", vertsPtr)
	local function valid(t)
		return t.mat < numMats and t.v[0] < numVerts and t.v[1] < numVerts and t.v[2] < numVerts
	end

	local m = LIGHT_MARGIN
	local boxes = {}
	for i = 0, numTris - 1 do
		local t = tris[i]
		if valid(t) and isLight[t.mat] then
			local a, b, c = verts[t.v[0]], verts[t.v[1]], verts[t.v[2]]
			boxes[#boxes + 1] = {
				math.min(a.x, b.x, c.x) - m, math.max(a.x, b.x, c.x) + m,
				math.min(a.y, b.y, c.y) - m, math.max(a.y, b.y, c.y) + m,
				math.min(a.z, b.z, c.z) - m, math.max(a.z, b.z, c.z) + m }
		end
	end
	if #boxes == 0 then
		return result
	end

	for i = 0, numTris - 1 do
		local t = tris[i]
		if valid(t) and not isLight[t.mat] and not result[mats[t.mat]] then
			local a, b, c = verts[t.v[0]], verts[t.v[1]], verts[t.v[2]]
			local x, y, z = (a.x + b.x + c.x) / 3, (a.y + b.y + c.y) / 3, (a.z + b.z + c.z) / 3
			for _, bx in ipairs(boxes) do
				if x >= bx[1] and x <= bx[2] and y >= bx[3] and y <= bx[4] and z >= bx[5] and z <= bx[6] then
					result[mats[t.mat]] = true
					break
				end
			end
		end
	end
	return result
end

local function isGlass(material, r, g, b, a)
	return a < 255 and math.abs(r - g) < 16 and math.abs(g - b) < 16 and textureName(material) == "vehiclegeneric256"
end

-- Цвет стекла при тонировке level (1..4 = 25..100%): пропускает (1 - k) света
local function tintColor(r, g, b, a, level)
	local k = level / 4
	local dim = (1 - k) * (1 - k)
	return math.floor(r * dim), math.floor(g * dim), math.floor(b * dim), 255 - math.floor((255 - a) * (1 - k))
end
assert(select(4, tintColor(255, 255, 255, 128, 4)) == 255 and tintColor(255, 255, 255, 128, 4) == 0)

local function forEachObject(car, fn)
	for _, comp in ipairs(mad.get_all_vehicle_components(car)) do
		for _, obj in ipairs(comp:get_objects()) do
			fn(obj)
		end
	end
end

-- mats - материалы, которым мы задали цвет. Сбрасываем только их: reset_color на краске
-- кузова портил цвета (новая машина получала цвета прошлой)
local function applyTint(car, level, mats)
	local seen = {}
	forEachObject(car, function(obj)
		local open = obj:get_atomic_flag(ATOMIC_WINDOW_OPEN)
		local over = glassOverLights(obj:get_pointer())
		for _, mat in ipairs(obj:get_materials()) do
			local p = mat:get_pointer()
			if not seen[p] then
				seen[p] = true
				if open then
					if mats[p] then
						mat:reset_color()   -- окно опущено: игра прячет стекло сама
						mats[p] = nil
					end
				else
					local r, g, b, a = mat:get_color()
					if mats[p] or (not over[p] and isGlass(p, r, g, b, a)) then
						if not mats[p] then
							mats[p] = { r, g, b, a } -- исходный цвет: get_color после set_color не доверяем
						end
						local c = mats[p]
						mat:set_color(tintColor(c[1], c[2], c[3], c[4], level))
					end
				end
			end
		end
	end)
end

local function resetTint(car, mats)
	forEachObject(car, function(obj)
		for _, mat in ipairs(obj:get_materials()) do
			if mats[mat:get_pointer()] then
				mat:reset_color()
			end
		end
	end)
end

-- Своя машина с видом из салона - изнутри стёкла не затемняем
local function isFirstPersonIn(car)
	local active = memory.getuint8(CAMERA_ACTIVE_CAM)
	if active > 2 then
		active = 0
	end
	if memory.getuint16(CAMERA_CAMS + active * CAM_SIZE + CAM_MODE) == MODE_1STPERSON then
		return true
	end
	local cx, cy, cz = getActiveCameraCoordinates()
	local x, y, z = getCarCoordinates(car)
	return getDistanceBetweenCoords3d(cx, cy, cz, x, y, z) < FIRST_PERSON_CAM_DIST
end

-- Каждый кадр: поставить/снять тонировку машинам в стриме
local function updateTint()
	if not mad then
		return
	end

	local want = {}
	for id, level in pairs(tint) do
		local ok, car = sampGetCarHandleBySampVehicleId(id)
		if ok and doesVehicleExist(car) then
			want[car] = level
		end
	end
	if isCharInAnyCar(PLAYER_PED) then
		local car = storeCarCharIsInNoSave(PLAYER_PED)
		if want[car] and isFirstPersonIn(car) then
			want[car] = nil
		end
	end

	-- Handle машины мог достаться новой машине: её не трогаем, запись забываем
	for car, st in pairs(tinted) do
		local same = doesVehicleExist(car) and getCarPointer(car) == st.ptr
		if not same or not want[car] then
			if same then
				pcall(resetTint, car, st.mats)
			end
			tinted[car] = nil
		end
	end

	local now = os.clock()
	for car, level in pairs(want) do
		local st = tinted[car]
		if not st then
			st = { ptr = getCarPointer(car), mats = {}, at = 0 }
			tinted[car] = st
		end
		if st.level ~= level or now - st.at >= TINT_REAPPLY then
			st.level, st.at = level, now -- и при ошибке: не повторять её каждый кадр
			local ok, err = pcall(applyTint, car, level, st.mats)
			if not ok then
				log("tint car %d: %s", car, tostring(err))
			end
		end
	end
end

local function clearTint()
	for car, st in pairs(tinted) do
		if mad and doesVehicleExist(car) and getCarPointer(car) == st.ptr then
			pcall(resetTint, car, st.mats)
		end
	end
	tint = {}
	tinted = {}
end

local function readHandling(bs)
	local vehicleId = raknetBitStreamReadInt16(bs)
	local count = raknetBitStreamReadInt8(bs)

	if vehicleId <= 0 or count <= 0 or count > 16 then
		return
	end

	local fields = {}
	for _ = 1, count do
		local field = raknetBitStreamReadInt8(bs)
		local value = raknetBitStreamReadFloat(bs)

		-- Защита от мусора: неизвестные поля и значения вне пределов отбрасываются
		if field == FIELD_CLEARANCE then
			if value == value and math.abs(value) <= CLEARANCE_LIMIT then
				fields[field] = value
			end
		elseif (field == FIELD_MAX_VELOCITY or FIELD_OFFSETS[field]) and value >= MULT_MIN and value <= MULT_MAX then
			fields[field] = value
		end
	end

	local e = entries[vehicleId]
	if not e then
		e = { id = vehicleId, created = os.clock() }
		entries[vehicleId] = e
	end
	e.fields = fields
	e.dirty = true
end

------------------------------------------------------------------------------------------
-- События MoonLoader
------------------------------------------------------------------------------------------

local tracersCommand = false

local function toggleTracers()
	tracersEnabled = not tracersEnabled
	tracers = {}
	sampAddChatMessage(tracersEnabled and "[SFRP] Трассера выстрелов включены." or "[SFRP] Трассера выстрелов отключены.", 0xFFFFFF)
end

local function resetSession()
	serverFeatures = 0
	sentTyping = false
	typing = {}
	tracersEnabled = false
	tracers = {}
	clearTint()
	-- Команду держим только на сервере, который подтвердил трассера: на чужом /tracers - его
	if tracersCommand then
		sampUnregisterChatCommand("tracers")
		tracersCommand = false
	end
end

local function handlePacket(bs)
	raknetBitStreamSetReadOffset(bs, 8)
	local id = raknetBitStreamReadInt32(bs)

	if id == ID_HELLO then
		raknetBitStreamReadInt16(bs)
		serverFeatures = bit.band(raknetBitStreamReadInt32(bs), features())
		if has(F_TRACERS) and not tracersCommand then
			tracersCommand = sampRegisterChatCommand("tracers", toggleTracers)
		end

	elseif id == ID_TYPING then
		local playerId = raknetBitStreamReadInt16(bs)
		typing[playerId] = raknetBitStreamReadInt8(bs) ~= 0 or nil

	elseif id == ID_HANDLING_SET then
		readHandling(bs)

	elseif id == ID_HANDLING_RESET then
		resetEntry(raknetBitStreamReadInt16(bs))

	elseif id == ID_TINT then
		local vehicleId = raknetBitStreamReadInt16(bs)
		local level = raknetBitStreamReadInt8(bs)
		tint[vehicleId] = (level >= 1 and level <= 4) and level or nil
	end
end

function onReceiveRpc(id, bs)
	if id ~= RPC_WORLD_VEHICLE_REMOVE and id ~= RPC_SERVER_QUIT and id ~= RPC_WORLD_PLAYER_REMOVE then
		return
	end

	local ok, err = pcall(function()
		raknetBitStreamResetReadPointer(bs)
		local entityId = raknetBitStreamReadInt16(bs)
		raknetBitStreamResetReadPointer(bs)

		if id ~= RPC_WORLD_VEHICLE_REMOVE then
			typing[entityId] = nil
		else
			if buffers[entityId] then
				-- Снимаем копию до того, как SA-MP удалит машину
				detachVehicle(entityId)
			end
			-- Цвета возвращаем до удаления: новая машина по тому же адресу не должна их унаследовать
			tint[entityId] = nil
			local okCar, car = sampGetCarHandleBySampVehicleId(entityId)
			local st = okCar and tinted[car]
			if st and mad and doesVehicleExist(car) and getCarPointer(car) == st.ptr then
				resetTint(car, st.mats)
			end
			if okCar then
				tinted[car] = nil
			end
		end
	end)

	if not ok then
		log("rpc error: %s", tostring(err))
	end
end

function onReceivePacket(id, bs)
	if id == PACKET_DISCONNECTION_NOTIFICATION or id == PACKET_CONNECTION_LOST or id == PACKET_CONNECTION_BANNED then
		detachAll()
		clearTint()
		return
	end

	if id == PACKET_BULLET_SYNC then
		if tracersEnabled then
			pcall(function()
				raknetBitStreamSetReadOffset(bs, 8) -- id пакета, затем id стрелявшего
				readBullet(bs, raknetBitStreamReadInt16(bs))
				raknetBitStreamResetReadPointer(bs)
			end)
		end
		return
	end

	if id ~= PACKET_ID then
		return
	end

	local ok, err = pcall(handlePacket, bs)
	if not ok then
		log("packet error: %s", tostring(err))
	end

	return false
end

function onSendPacket(id, bs)
	if id == PACKET_BULLET_SYNC and tracersEnabled then
		pcall(function()
			raknetBitStreamSetReadOffset(bs, 8)
			readBullet(bs, localPlayerId())
			raknetBitStreamResetReadPointer(bs)
		end)
	end
end

-- Скрипт выгружается (ошибка, Ctrl+R, выход) - возвращаем машинам исходный handling
function onScriptTerminate(script, quitGame)
	if script == thisScript() and not quitGame then
		detachAll()
		clearTint()
	end
end

------------------------------------------------------------------------------------------
-- Проверка версии: version.txt ("1.2.3") в репозитории на GitHub
------------------------------------------------------------------------------------------

local updateNotice              -- текст для чата, когда вышла новая версия

local function checkVersion()
	local path = os.getenv("TEMP") .. "\\sfrp-version.txt"
	os.remove(path)
	-- ?t= - мимо кэша WinINet
	downloadUrlToFile(VERSION_URL .. "?t=" .. os.time(), path, function(_, status)
		if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then
			return
		end
		local f = io.open(path, "r")
		local latest = f and f:read("*a"):match("^%s*(%d+%.%d+%.%d+)")
		if f then
			f:close()
		end
		os.remove(path)
		if not latest then
			log("version check: no version in %s", VERSION_URL)
		elseif versionCode(latest) > versionCode(VERSION) then
			updateNotice = string.format("[SFRP] Вышла новая версия скрипта: %s (у вас %s).", latest, VERSION)
		end
	end)
end

local function isPaused()
	if isGamePaused then
		local ok, paused = pcall(isGamePaused)
		return ok and paused
	end
	return false
end

function main()
	if not isSampLoaded() or not isSampfuncsLoaded() then
		return
	end

	while not isSampAvailable() do
		wait(100)
	end

	local okMad, res = pcall(require, "MoonAdditions")
	if okMad and type(res) == "table" and res.get_all_vehicle_components then
		mad = res
	else
		log("tint unavailable: no moonloader/lib/MoonAdditions.dll (%s)", tostring(res))
	end

	tracerFont = renderCreateFont("Arial", 8, 5) -- жирный + обводка
	local started = localClock()
	local versionChecked = false

	local wasConnected = false
	local lastTick = localClock()
	local resumeUntil = 0
	local nextHandling = 0

	while true do
		wait(0)

		local ok, err = pcall(function()
			local now = localClock()

			-- Свёрнуто / пауза / большой разрыв кадров (ALT+TAB) - ждём и не трогаем память
			local paused = isPaused()
			if paused or now - lastTick > GAP_AS_PAUSE then
				resumeUntil = now + RESUME_GRACE
			end
			lastTick = now

			if paused or now < resumeUntil then
				return
			end

			-- GAMESTATE_CONNECTED = 3: (пере)подключились - представляемся серверу
			local connected = sampGetGamestate() == 3
			if wasConnected and not connected then
				detachAll()
				clearTint()
			end
			if connected and not wasConnected then
				entries = {}
				resetSession()
				sendHello()
			end
			wasConnected = connected

			if not connected then
				return
			end

			if not versionChecked and now - started >= VERSION_CHECK_DELAY then
				versionChecked = true
				checkVersion()
			end
			-- Только на нашем сервере (он ответил на приветствие)
			if updateNotice and serverFeatures ~= 0 then
				sampAddChatMessage(updateNotice, 0xFFD030)
				sampAddChatMessage("[SFRP] Скачать: " .. DOWNLOAD_SITE, 0xFFD030)
				updateNotice = nil
			end

			updateTyping()
			drawTyping()
			updateTint()
			if tracersEnabled then
				drawTracers()
			end

			if now >= nextHandling then
				nextHandling = now + 0.1
				for vehicleId, e in pairs(entries) do
					local okEntry, errEntry = pcall(processEntry, vehicleId, e)
					if not okEntry then
						log("veh %d: error %s", vehicleId, tostring(errEntry))
						entries[vehicleId] = nil
					end
				end
			end
		end)

		if not ok then
			log("main loop error: %s", tostring(err))
		end
	end
end
