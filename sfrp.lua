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
local VERSION = "1.1.0"
local VERSION_URL = "https://raw.githubusercontent.com/timmylich/master-script/main/version.txt"
local DOWNLOAD_SITE = "dl.sf-rp.com"
local VERSION_CHECK_DELAY = 30.0
local INFO_DELAY = 30.0         -- с после входа: сообщение о скрипте и /sfrp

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
local RPC_INIT_GAME = 139       -- приходит при каждом входе на сервер, в т.ч. после GMX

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

-- Сообщения в чат: "[SFRP]" и выделенное - голубым, остальное - светлым
local CHAT_ACCENT = 0x68A8BA

local function hl(s)
	return "{68A8BA}" .. s .. "{EBEBEB}"
end

local function chat(text)
	sampAddChatMessage("[SFRP]{EBEBEB} " .. text, CHAT_ACCENT)
end

------------------------------------------------------------------------------------------
-- Настройки игрока: moonloader/config/sfrp.ini, строки key=value. Меняются в /sfrp
------------------------------------------------------------------------------------------

local CONFIG_PATH = getWorkingDirectory() .. "\\config\\sfrp.ini"
local CONFIG_SAVE_DELAY = 1.0   -- с: ползунок меняет значение каждый кадр - файл пишем после паузы

-- [ключ] = { по умолчанию, мин, макс, дробное }
local CONFIG = {
	mode = { 0, 0, 2 },                     -- снег: 0 - выключен, 1 - вместо дождя, 2 - всегда
	season = { 0, 0, 1e9 },                 -- сезон последнего автопереключения снега
	density = { 100, 25, 500 },             -- интенсивность снега, %
	sync_tint = { 1, 0, 1 },
	sync_handling = { 1, 0, 1 },
	snow_size = { 100, 25, 400 },           -- размер снежинок, %
	show_typing = { 1, 0, 1 },              -- значок у тех, кто печатает
	send_typing = { 1, 0, 1 },              -- сообщать серверу, что я печатаю
	tracers = { 0, 0, 1 },                  -- трассера выстрелов (/tracers)
	join_info = { 1, 0, 1 },                -- сообщение о скрипте после входа
	check_updates = { 1, 0, 1 },
	tracer_life = { 30, 1, 600 },           -- с
	tracer_max = { 300, 10, 2000 },
	tracer_width = { 1.5, 1, 5, true },
	tracer_names = { 1, 0, 1 },
	tracer_c0 = { 0xFFFFFF, 0, 0xFFFFFF },  -- промах
	tracer_c1 = { 0xFF3030, 0, 0xFFFFFF },  -- игрок
	tracer_c2 = { 0x3080FF, 0, 0xFFFFFF },  -- транспорт
	tracer_c3 = { 0xFFD030, 0, 0xFFFFFF },  -- объект
}

local cfg = {}
for key, c in pairs(CONFIG) do
	cfg[key] = c[1]
end
local cfgDirtyAt                -- время последнего несохранённого изменения

local function setConfig(key, value)
	local c = CONFIG[key]
	if not c[4] then
		value = math.floor(value + 0.5)
	end
	cfg[key] = math.min(math.max(value, c[2]), c[3])
	cfgDirtyAt = localClock()
end

local function saveConfig()
	cfgDirtyAt = nil
	createDirectory(getWorkingDirectory() .. "\\config")
	local f = io.open(CONFIG_PATH, "w")
	if not f then
		print("config: can't write " .. CONFIG_PATH)
		return
	end
	local keys = {}
	for key in pairs(CONFIG) do
		keys[#keys + 1] = key
	end
	table.sort(keys)
	f:write("[sfrp]\n")
	for _, key in ipairs(keys) do
		f:write(key, "=", tostring(cfg[key]), "\n")
	end
	f:close()
end

local function loadConfig()
	local f = io.open(CONFIG_PATH, "r")
	if not f then
		return
	end
	for key, value in f:read("*a"):gmatch("([%w_]+)%s*=%s*([^\r\n]+)") do
		local n = tonumber(value)
		if CONFIG[key] and n and n == n then
			setConfig(key, n)
		end
	end
	f:close()
	cfgDirtyAt = nil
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
	local state = has(F_TYPING) and cfg.send_typing == 1 and sampIsChatInputActive()
	if state ~= sentTyping then
		sentTyping = state
		send(ID_TYPING, function(bs)
			raknetBitStreamWriteInt8(bs, state and 1 or 0)
		end)
	end
end

local function drawTyping()
	if cfg.show_typing == 0 or next(typing) == nil then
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

-- bullet sync hitType: 0 - мимо, 1 - игрок, 2 - транспорт, 3 - объект, 4 - объект игрока
local TRACER_COLOR_KEYS = { [0] = "tracer_c0", [1] = "tracer_c1", [2] = "tracer_c2", [3] = "tracer_c3", [4] = "tracer_c3" }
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
-- Пакеты приходят чужие: мусор молча отбрасываем, ошибка - только в лог по вызову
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

	while #tracers >= cfg.tracer_max do
		table.remove(tracers, 1)
	end
	v.hit = TRACER_COLOR_KEYS[hitType] and hitType or 0
	v.at = localClock()
	v.from = playerLabel(shooterId)
	if hitType == 1 then
		v.to = playerLabel(hitId)
	elseif hitType == 2 then
		local ok, car = sampGetCarHandleBySampVehicleId(hitId)
		v.to = ok and doesVehicleExist(car) and string.format("%s [%d]", getNameOfVehicleModel(getCarModel(car)), hitId)
			or string.format("Транспорт [%d]", hitId)
	end
	tracers[#tracers + 1] = v
end

local function localPlayerId()
	local ok, id = sampGetPlayerIdByCharHandle(PLAYER_PED)
	return ok and id or nil
end

-- Своя пуля вылетает почти из камеры (в виде от третьего ~1.1 м)
local TRACER_NEAR = 1.5

-- Отрезок (x1, y1)-(x2, y2), обрезанный по экрану w x h (Лианг-Барски); nil - весь снаружи
local function clipEdge(p, q, t0, t1)
	if p == 0 then
		if q < 0 then
			return nil
		end
	elseif p < 0 then
		t0 = math.max(t0, q / p)
	else
		t1 = math.min(t1, q / p)
	end
	return t0, t1
end

local function clipToScreen(x1, y1, x2, y2, w, h)
	local dx, dy = x2 - x1, y2 - y1
	local t0, t1 = clipEdge(-dx, x1, 0, 1)
	if t0 then t0, t1 = clipEdge(dx, w - x1, t0, t1) end
	if t0 then t0, t1 = clipEdge(-dy, y1, t0, t1) end
	if t0 then t0, t1 = clipEdge(dy, h - y1, t0, t1) end
	if not t0 or t0 > t1 then
		return nil
	end
	return x1 + dx * t0, y1 + dy * t0, x1 + dx * t1, y1 + dy * t1
end
do
	local a, b, c, d = clipToScreen(-50, 50, 150, 50, 100, 100)
	assert(a == 0 and b == 50 and c == 100 and d == 50 and clipToScreen(-50, -10, 150, -10, 100, 100) == nil)
end

local function drawTracers()
	local now = localClock()
	local life = cfg.tracer_life
	while tracers[1] and tracers[1].at + life < now do
		table.remove(tracers, 1)
	end
	if not tracers[1] then
		return
	end

	--[[
		Экранные точки считаем сами. convert3DCoordsToScreen для точки далеко сбоку от взгляда
		даёт координаты в десятки тысяч пикселей (или вовсе не считает за дальностью прорисовки),
		и линия с таким концом не рисовалась: трассер пропадал при повороте камеры. Здесь
		отрезок режется плоскостью перед камерой и краями экрана, рисуется видимая часть.
		Масштаб и центр проекции берём у игры по трём точкам в 10 м перед камерой.
	]]
	local cx, cy, cz = getActiveCameraCoordinates()
	local px, py, pz = getActiveCameraPointAt()
	local fx, fy, fz = px - cx, py - cy, pz - cz
	local len = math.sqrt(fx * fx + fy * fy + fz * fz)
	if len < 0.001 then
		return
	end
	fx, fy, fz = fx / len, fy / len, fz / len
	local flat = math.sqrt(fx * fx + fy * fy)
	if flat < 0.001 then
		return                  -- взгляд строго вверх/вниз: "вправо" не определено
	end
	local rx, ry = fy / flat, -fx / flat                            -- вправо (без крена)
	local ux, uy, uz = ry * fz, -rx * fz, rx * fy - ry * fx         -- вверх = вправо x вперёд

	local mx, my, mz = cx + fx * 10, cy + fy * 10, cz + fz * 10
	local ox, oy = convert3DCoordsToScreen(mx, my, mz)
	local sxRight = convert3DCoordsToScreen(mx + rx, my + ry, mz)
	local _, syUp = convert3DCoordsToScreen(mx + ux, my + uy, mz + uz)
	local kx, ky = (sxRight - ox) * 10, (syUp - oy) * 10
	if kx == 0 or ky == 0 then
		return
	end

	local w, h = getScreenResolution()
	local function project(x, y, z, depth)
		local dx, dy, dz = x - cx, y - cy, z - cz
		return ox + kx * (dx * rx + dy * ry) / depth, oy + ky * (dx * ux + dy * uy + dz * uz) / depth
	end
	local function onScreen(x, y)
		return x >= 0 and x <= w and y >= 0 and y <= h
	end

	local width = cfg.tracer_width
	local names = cfg.tracer_names == 1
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
			local x1, y1 = project(ax, ay, az, math.max(d1, TRACER_NEAR))
			local x2, y2 = project(bx, by, bz, math.max(d2, TRACER_NEAR))
			local color = 0xFF000000 + cfg[TRACER_COLOR_KEYS[v.hit]]

			local l1, t1, l2, t2 = clipToScreen(x1, y1, x2, y2, w, h)
			if l1 then
				renderDrawLine(l1, t1, l2, t2, width, color)
			end
			if names and d1 >= TRACER_NEAR and v.from and onScreen(x1, y1) then
				renderFontDrawText(tracerFont, v.from, x1 + 4, y1 - 14, TRACER_TEXT)
			end
			if d2 >= TRACER_NEAR and onScreen(x2, y2) then
				renderDrawBox(x2 - 2, y2 - 2, 4, 4, color)
				if names and v.to then
					renderFontDrawText(tracerFont, "> " .. v.to, x2 + 4, y2 + 2, color)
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

-- Вне блока - только то, что нужно остальному скрипту (у Lua не больше 200 локальных на файл)
local tint, tinted, resetTint, updateTint, clearTint

do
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

	tint = {}                 -- [sampVehicleId] = 1..4
	tinted = {}               -- [carHandle] = { level, at }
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

	function resetTint(car, mats)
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
	function updateTint()
		if not mad then
			return
		end

		local want = {}
		for id, level in pairs(cfg.sync_tint == 1 and tint or {}) do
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

	function clearTint()
		for car, st in pairs(tinted) do
			if mad and doesVehicleExist(car) and getCarPointer(car) == st.ptr then
				pcall(resetTint, car, st.mats)
			end
		end
		tint = {}
		tinted = {}
	end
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
-- Снег (как CSnow в мобильном клиенте x64mc): 0 - выключен, 1 - вместо дождя (сила как у
-- дождя), 2 - всегда. Пока снег включён, капли и брызги дождя не рисуются.
-- 1 декабря режим "выключен" сам становится "вместо дождя", 1 марта - обратно (раз за сезон).
--
-- MoonLoader рисует поверх кадра, без буфера глубины: стены прячут снежинки проверкой
-- видимости, по несколько снежинок за кадр.
------------------------------------------------------------------------------------------

local SNOW_OFF, SNOW_RAIN, SNOW_ALWAYS = 0, 1, 2
local SNOW_MODES = { [SNOW_OFF] = "Выключен", [SNOW_RAIN] = "Вместо дождя", [SNOW_ALWAYS] = "Всегда включен" }
-- Вне блока - только то, что нужно остальному скрипту (у Lua не больше 200 локальных на файл)
local applySnowSeason, hideRain, drawSnow

do
	-- Куб меньше, чем у телефона (16 м), а снежинок больше: в кадр ПК (широкий FOV, высокое
	-- разрешение) иначе попадали в основном далёкие точки в 1-2 пикселя, и рядом снега не было
	local SNOW_MAX = 900            -- при интенсивности 100%
	local SNOW_RADIUS = 12.0        -- половина стороны куба вокруг камеры
	local SNOW_ABOVE = 12.0         -- снежинки появляются выше камеры...
	local SNOW_BELOW = 5.0          -- ...и пропадают ниже неё
	local SNOW_CASTS = 32           -- поисков земли за кадр
	local SNOW_SIGHTS = 64          -- проверок видимости за кадр
	local SNOW_DRIFT_MAX = 2.5      -- м/с: снос ветром
	local SNOW_LINGER = 1.2         -- с: упавшая снежинка ещё видна

	-- GTA SA 1.0 US (gta-reversed)
	local WEATHER_RAIN = 0xC81324
	local WEATHER_WIND = 0xC812F0
	local WEATHER_WIND_DIR = 0xC813E0
	local WEATHER_UNDERWATERNESS = 0xC8132C
	local WEATHER_IN_TUNNELNESS = 0xC81334
	-- CWeather::RenderRainStreaks, CWeather::AddRain - void __cdecl(): первый байт заменяем на ret
	local RAIN_FUNCS = { 0x72AF70, 0x72A9A0 }
	local RET = 0xC3

	local flakes = {}
	local snowActive = 0
	local snowTime, snowLast = 0, 0
	local snowCam = { 0, 0, 0 }
	local snowSight = 1             -- с какой снежинки продолжить проверки видимости
	local rainBytes                 -- исходные первые байты RAIN_FUNCS, пока дождь скрыт

	-- Значение сезона на дату: нечётное с 1 декабря до конца февраля, чётное в остальное время
	local function snowSeason(t)
		if t.month == 12 then
			return t.year * 2 + 1
		elseif t.month <= 2 then
			return (t.year - 1) * 2 + 1
		end
		return t.year * 2
	end
	assert(snowSeason({ year = 2026, month = 12 }) == snowSeason({ year = 2027, month = 2 })
		and snowSeason({ year = 2027, month = 3 }) % 2 == 0 and snowSeason({ year = 2026, month = 11 }) % 2 == 0)

	-- Раз за сезон: 1 декабря "выключен" -> "вместо дождя", 1 марта - обратно
	function applySnowSeason()
		local season = snowSeason(os.date("*t"))
		if season ~= cfg.season then
			if season % 2 == 1 and cfg.mode == SNOW_OFF then
				cfg.mode = SNOW_RAIN
			elseif season % 2 == 0 and cfg.mode == SNOW_RAIN then
				cfg.mode = SNOW_OFF
			end
			cfg.season = season
			saveConfig()
		end
	end

	function hideRain(hide)
		if hide and not rainBytes then
			rainBytes = {}
			for i, addr in ipairs(RAIN_FUNCS) do
				rainBytes[i] = memory.getuint8(addr, true)
				memory.setuint8(addr, RET, true)
			end
		elseif not hide and rainBytes then
			for i, addr in ipairs(RAIN_FUNCS) do
				-- другой мод мог перехватить функцию после нас - тогда его байт не трогаем
				if memory.getuint8(addr, true) == RET then
					memory.setuint8(addr, rainBytes[i], true)
				end
			end
			rainBytes = nil
		end
	end

	-- 0..1; 0 - снега в этом кадре нет.
	-- shortcut: нет проверки CCullZones::CamNoRain (зоны "без дождя" под мостами), крыши ловит поиск земли
	local function snowIntensity()
		if cfg.mode == SNOW_OFF or getActiveInterior() ~= 0 or memory.getfloat(WEATHER_UNDERWATERNESS) > 0.0
			or memory.getfloat(WEATHER_IN_TUNNELNESS) > 0.5 then
			return 0.0
		end
		local rain = math.min(math.max(memory.getfloat(WEATHER_RAIN), 0.0), 1.0)
		return cfg.mode == SNOW_ALWAYS and math.max(rain, 0.6) or rain
	end

	local function respawnFlake(f, cx, cy, cz, top)
		f.x = cx + (math.random() * 2 - 1) * SNOW_RADIUS
		f.y = cy + (math.random() * 2 - 1) * SNOW_RADIUS
		f.z = top and cz + SNOW_ABOVE * (0.5 + math.random() * 0.5) or cz - SNOW_BELOW + math.random() * (SNOW_ABOVE + SNOW_BELOW)
		f.speed = 0.9 + math.random() * 0.7
		f.phase = math.random() * 6.2832
		f.size = 0.04 + math.random() * 0.04
		f.landed = -1.0             -- <0 падает, иначе секунд с приземления
		f.needGround = true
		f.visible = false
	end

	-- Первая крыша, машина или объект над землёй в столбце снежинки
	local function findGround(f, cz)
		local ok, cp = processLineOfSight(f.x, f.y, cz + 40.0, f.x, f.y, cz - 40.0, true, true, false, true, false, false, false, false)
		f.groundZ = ok and cp.pos[3] or -10000.0
		f.needGround = false
		if f.z < f.groundZ then
			f.landed = SNOW_LINGER  -- под крышей: туда снег не попадает
		end
	end

	function drawSnow()
		local now = localClock()
		local dt = math.min(math.max(now - snowLast, 0.0), 0.1)
		snowLast = now

		local intensity = snowIntensity()
		local active = math.floor(SNOW_MAX * intensity * cfg.density / 100)
		if active == 0 then
			snowActive = 0
			return
		end

		local cx, cy, cz = getActiveCameraCoordinates()
		-- Телепорт, спавн: начинаем заново вокруг новой точки
		if math.abs(cx - snowCam[1]) > SNOW_RADIUS or math.abs(cy - snowCam[2]) > SNOW_RADIUS
			or math.abs(cz - snowCam[3]) > SNOW_ABOVE then
			snowActive = 0
		end
		snowCam[1], snowCam[2], snowCam[3] = cx, cy, cz
		for i = snowActive + 1, active do
			flakes[i] = flakes[i] or {}
			respawnFlake(flakes[i], cx, cy, cz, false)
		end
		snowActive = active

		snowTime = snowTime + dt
		local drift = 0.5 + memory.getfloat(WEATHER_WIND) * 2.0
		local wx, wy = memory.getfloat(WEATHER_WIND_DIR) * drift, memory.getfloat(WEATHER_WIND_DIR + 4) * drift
		-- Сильный снос гонит снежинки через край куба: снег шёл бы только с одной стороны
		if wx ~= wx or wy ~= wy then
			wx, wy = 0.0, 0.0
		end
		wx = math.min(math.max(wx, -SNOW_DRIFT_MAX), SNOW_DRIFT_MAX)
		wy = math.min(math.max(wy, -SNOW_DRIFT_MAX), SNOW_DRIFT_MAX)

		local casts = 0
		for i = 1, active do
			local f = flakes[i]
			if f.landed >= 0.0 then
				f.landed = f.landed + dt
				if f.landed > SNOW_LINGER then
					respawnFlake(f, cx, cy, cz, true)
				end
			else
				f.z = f.z - f.speed * dt
				f.x = f.x + (wx + math.sin(snowTime * 1.3 + f.phase) * 0.35) * dt
				f.y = f.y + (wy + math.cos(snowTime * 1.1 + f.phase) * 0.35) * dt

				-- Куб едет за камерой: вышедшая с одной стороны снежинка входит с другой
				if f.x - cx > SNOW_RADIUS then f.x = f.x - 2 * SNOW_RADIUS; f.needGround = true
				elseif f.x - cx < -SNOW_RADIUS then f.x = f.x + 2 * SNOW_RADIUS; f.needGround = true end
				if f.y - cy > SNOW_RADIUS then f.y = f.y - 2 * SNOW_RADIUS; f.needGround = true
				elseif f.y - cy < -SNOW_RADIUS then f.y = f.y + 2 * SNOW_RADIUS; f.needGround = true end
				if f.z < cz - SNOW_BELOW or f.z > cz + SNOW_ABOVE + 4.0 then
					respawnFlake(f, cx, cy, cz, true)
				end

				if f.needGround and casts < SNOW_CASTS then
					casts = casts + 1
					findGround(f, cz)
				end
				if not f.needGround and f.landed < 0.0 and f.z <= f.groundZ then
					f.z = f.groundZ + 0.03
					f.landed = 0.0
				end
			end
		end

		-- shortcut: видимость обновляется по кругу (~0.25 с на все), снежинка у края стены может мелькнуть
		-- при большой интенсивности - больше проверок, чтобы круг не растягивался
		for _ = 1, math.min(math.max(SNOW_SIGHTS, math.ceil(active / 16)), active) do
			if snowSight > active then
				snowSight = 1
			end
			local f = flakes[snowSight]
			f.visible = isLineOfSightClear(cx, cy, cz, f.x, f.y, f.z, true, false, false, true, false)
			snowSight = snowSight + 1
		end

		local px, py, pz = getActiveCameraPointAt()
		local fx, fy, fz = px - cx, py - cy, pz - cz
		local len = math.sqrt(fx * fx + fy * fy + fz * fz)
		if len < 0.001 then
			return
		end
		fx, fy, fz = fx / len, fy / len, fz / len

		-- Ночью тусклее, иначе снежинки светятся в темноте
		local hour = getTimeOfDay()
		local light = (hour >= 7 and hour < 20) and 1.0 or (hour == 6 or hour == 20) and 0.75 or 0.5
		local rgb = math.floor(235 * light) * 0x10101
		local _, sh = getScreenResolution()
		local scale = sh * 0.35     -- метры -> пиксели на расстоянии 1 м (FOV ~70)
		local k = cfg.snow_size / 100  -- размер из /sfrp

		for i = 1, active do
			local f = flakes[i]
			-- ждущие поиска земли тоже рисуем: иначе у края куба, куда переносятся снежинки, пусто
			if f.visible and f.landed <= SNOW_LINGER then
				local dx, dy, dz = f.x - cx, f.y - cy, f.z - cz
				if dx * fx + dy * fy + dz * fz >= 0.3 then  -- не за камерой
					local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
					local a = math.min(1.0, (dist - 0.5) / 1.5) * math.min(1.0, (SNOW_RADIUS * 1.2 - dist) / (SNOW_RADIUS * 0.4))
					if f.landed >= 0.0 then
						a = a * (1.0 - f.landed / SNOW_LINGER)
					end
					if a > 0.0 then
						local alpha = math.floor(220 * a * math.min(1.0, 0.5 + intensity))
						local size = math.min(6.0 * k, math.max(1.5, f.size * scale / dist * k))
						local sx, sy = convert3DCoordsToScreen(f.x, f.y, f.z)
						renderDrawPolygon(sx, sy, size, size, 6, 0, alpha * 0x1000000 + rgb)
					end
				end
			end
		end
	end
end

------------------------------------------------------------------------------------------
-- Проверка версии и обновление: version.txt ("1.2.3") и sfrp.lua из репозитория на GitHub.
-- Обновление - только по кнопке в /sfrp. Скачанный файл проверяем (компилируется, в нём
-- версия из version.txt), старый остаётся рядом как sfrp.lua.bak, скрипт перезапускается.
-- MoonAdditions.dll не обновляется: библиотека загружена в игру.
------------------------------------------------------------------------------------------

local SCRIPT_URL = "https://raw.githubusercontent.com/timmylich/master-script/main/sfrp.lua"
local UPDATE_TIMEOUT = 30.0     -- с: скачивание не закончилось - можно нажать ещё раз

local updateVersion             -- новая версия на GitHub; nil - нет или не проверяли
local updateChecked = false     -- проверили, новее нет
local updateStarted             -- localClock() начала скачивания; nil - не качаем
local reloadPending = false     -- файл заменён: перезапуск из main (не из колбэка скачивания)

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local text = f:read("*a")
	f:close()
	return text
end

local function checkVersion()
	local path = os.getenv("TEMP") .. "\\sfrp-version.txt"
	os.remove(path)
	-- ?t= - мимо кэша WinINet
	downloadUrlToFile(VERSION_URL .. "?t=" .. os.time(), path, function(_, status)
		if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then
			return
		end
		local latest = (readFile(path) or ""):match("^%s*(%d+%.%d+%.%d+)")
		os.remove(path)
		if not latest then
			log("version check: no version in %s", VERSION_URL)
		elseif versionCode(latest) > versionCode(VERSION) then
			updateVersion = latest
		else
			updateChecked = true
		end
	end)
end

-- Ставит скачанный файл на место текущего. nil - успех, иначе причина для чата
local function installUpdate(path, expected)
	local code = readFile(path)
	if not code or #code < 1000 then
		return "файл не скачался"
	end
	if code:match('\nlocal VERSION = "(%d+%.%d+%.%d+)"') ~= expected then
		return "в файле другая версия"
	end
	local ok, err = loadstring(code, "=sfrp.lua")
	if not ok then
		log("update: %s", tostring(err))
		return "файл повреждён"
	end

	local target = thisScript().path
	local backup = target .. ".bak"
	os.remove(backup)
	if not os.rename(target, backup) then
		return "нет доступа к " .. target
	end
	local f = io.open(target, "wb")
	local written = f and f:write(code) ~= nil
	if f then
		f:close()
	end
	if not written then
		os.remove(target)
		os.rename(backup, target)
		return "не удалось записать " .. target
	end
	return nil
end

local function startUpdate()
	if not updateVersion or (updateStarted and localClock() - updateStarted < UPDATE_TIMEOUT) then
		return
	end
	local expected = updateVersion
	local path = os.getenv("TEMP") .. "\\sfrp-update.lua"
	os.remove(path)
	updateStarted = localClock()
	chat("Скачиваю версию " .. hl(expected) .. "...")
	downloadUrlToFile(SCRIPT_URL .. "?t=" .. os.time(), path, function(_, status)
		if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then
			return
		end
		local err = installUpdate(path, expected)
		os.remove(path)
		updateStarted = nil
		if err then
			chat("Обновить не удалось: " .. err .. ". Скачать вручную: " .. hl(DOWNLOAD_SITE))
		else
			updateVersion = nil
			chat("Скрипт обновлён до версии " .. hl(expected) .. ", перезапускаю.")
			reloadPending = true
		end
	end)
end

------------------------------------------------------------------------------------------
-- Меню /sfrp (mimgui; без него команда пишет в чат, что меню нет). Стиль - как у таблицы
-- игроков nyt_scoreboard. Строки ImGui - UTF-8, а скрипт в CP1251: перевод через u8().
------------------------------------------------------------------------------------------

-- Вне блока - только то, что нужно остальному скрипту (у Lua не больше 200 локальных на файл)
local menuOpen, initMenu, toggleMenu

do
	local imgui                     -- mimgui; nil - меню нет
	local menuFont
	-- Буферы виджетов, общие для всех полей: значение из cfg кладём прямо перед виджетом
	local boolBuf, intBuf, floatBuf, colorBuf

	local MENU_WIDTH = 320

	local function u8(s)
		return (s:gsub("[\128-\255]", function(c)
			local b = c:byte()
			local code = b >= 0xC0 and b - 0xC0 + 0x410 or b == 0xA8 and 0x401 or b == 0xB8 and 0x451 or nil
			if not code then
				return "?"
			end
			return string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64)
		end))
	end
	assert(u8("\192\255\168\184") == "\208\144\209\143\208\129\209\145") -- АяЁё

	-- "(?)" справа от последнего элемента, текст - при наведении
	local function hint(text)
		imgui.SameLine()
		imgui.TextDisabled("(?)")
		if imgui.IsItemHovered() then
			imgui.SetTooltip("%s", u8(text))
		end
	end

	-- Возвращает: нажали ли, новое значение
	local function checkbox(label, value)
		boolBuf[0] = value
		local changed = imgui.Checkbox(u8(label), boolBuf)
		return changed, boolBuf[0]
	end

	local function configCheckbox(label, key)
		local changed, on = checkbox(label, cfg[key] == 1)
		if changed then
			setConfig(key, on and 1 or 0)
		end
		return changed, on
	end

	-- Подпись сверху, ползунок во всю ширину окна
	local function configSlider(label, key, format)
		local c = CONFIG[key]
		imgui.Text(u8(label))
		imgui.PushItemWidth(-1)
		if c[4] then
			floatBuf[0] = cfg[key]
			if imgui.SliderFloat("##" .. key, floatBuf, c[2], c[3], u8(format)) then
				setConfig(key, floatBuf[0])
			end
		else
			intBuf[0] = cfg[key]
			if imgui.SliderInt("##" .. key, intBuf, c[2], c[3], u8(format)) then
				setConfig(key, intBuf[0])
			end
		end
		imgui.PopItemWidth()
	end

	local function configColor(label, key)
		local c = cfg[key]
		colorBuf[0] = math.floor(c / 0x10000) / 255
		colorBuf[1] = math.floor(c / 0x100) % 0x100 / 255
		colorBuf[2] = c % 0x100 / 255
		if imgui.ColorEdit3(u8(label), colorBuf, imgui.ColorEditFlags.NoInputs) then
			local function byte(f)
				return math.floor(math.min(math.max(f, 0), 1) * 255 + 0.5)
			end
			setConfig(key, byte(colorBuf[0]) * 0x10000 + byte(colorBuf[1]) * 0x100 + byte(colorBuf[2]))
		end
	end

	local function drawMenu()
		local w, h = getScreenResolution()
		imgui.SetNextWindowPos(imgui.ImVec2(w / 2, h / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
		-- Ширина постоянная: элементы шириной -1 (во всё окно) не раздувают окно с AlwaysAutoResize
		imgui.SetNextWindowSizeConstraints(imgui.ImVec2(MENU_WIDTH, 0), imgui.ImVec2(MENU_WIDTH, h))
		imgui.Begin("##sfrp", menuOpen, imgui.WindowFlags.AlwaysAutoResize + imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.NoCollapse)

		imgui.BeginGroup()
		imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing, imgui.ImVec2(0, 2))
		imgui.PushFont(menuFont)
		imgui.Text("San Fierro RolePlay")
		imgui.PopFont()
		imgui.TextDisabled(u8("Настройки, версия ") .. VERSION)
		imgui.PopStyleVar(1)
		imgui.EndGroup()

		imgui.SameLine(MENU_WIDTH - 30)
		if imgui.Button("X", imgui.ImVec2(20, 20)) then
			menuOpen[0] = false
		end

		imgui.Separator()
		if updateVersion or updateStarted then
			local label = updateStarted and "Скачивание..." or "Обновить скрипт до " .. updateVersion
			if imgui.Button(u8(label), imgui.ImVec2(-1, 0)) and not updateStarted then
				startUpdate()
			end
		end

		local open = imgui.TreeNodeFlags.DefaultOpen
		if imgui.CollapsingHeader(u8("Снег"), open) then
			for mode = SNOW_OFF, SNOW_ALWAYS do
				if imgui.RadioButtonBool(u8(SNOW_MODES[mode]), cfg.mode == mode) and cfg.mode ~= mode then
					setConfig("mode", mode)
				end
			end
			configSlider("Интенсивность", "density", "%d%%")
			configSlider("Размер снежинок", "snow_size", "%d%%")
		end

		if imgui.CollapsingHeader(u8("Синхронизация"), open) then
			configCheckbox("Показывать, кто печатает", "show_typing")
			hint("Значок клавиатуры у игроков, которые пишут в чат.")
			configCheckbox("Сообщать, что я печатаю", "send_typing")
			hint("Выключено - другие игроки не увидят значок у вас.")
			configCheckbox("Синхронизировать тонировку", "sync_tint")
			hint("Тонировка стёкол, которую ставят в СТО.\nВыключено - стёкла всех машин без тонировки.")
			local changed, on = configCheckbox("Синхронизировать handling", "sync_handling")
			if changed and not on then
				detachAll()
			end
			hint("Дрифт-тюнинг и клиренс, которые ставят в СТО.\nВыключено - все машины ездят и стоят как стоковые.")
		end

		if has(F_TRACERS) and imgui.CollapsingHeader(u8("Трассера выстрелов")) then
			local changed, on = configCheckbox("Показывать трассера (/tracers)", "tracers")
			if changed then
				tracersEnabled = on
				tracers = {}
			end
			configSlider("Время показа", "tracer_life", "%d с")
			configSlider("Сколько хранить (самые старые удаляются)", "tracer_max", "%d")
			configSlider("Толщина линии", "tracer_width", "%.1f")
			configCheckbox("Подписи: ники и транспорт", "tracer_names")
			configColor("Промах", "tracer_c0")
			configColor("Попадание в игрока", "tracer_c1")
			configColor("Попадание в транспорт", "tracer_c2")
			configColor("Попадание в объект", "tracer_c3")
			if imgui.Button(u8("Очистить трассера"), imgui.ImVec2(-1, 0)) then
				tracers = {}
			end
		end

		if imgui.CollapsingHeader(u8("Прочее")) then
			configCheckbox("Сообщение о скрипте после входа", "join_info")
			configCheckbox("Проверять обновления", "check_updates")
			hint("Через 30 с после запуска - есть ли новая версия на GitHub.")
			if not updateVersion and not updateStarted then
				if imgui.Button(u8("Проверить сейчас"), imgui.ImVec2(-1, 0)) then
					checkVersion()
				end
				if updateChecked then
					imgui.TextDisabled(u8("Установлена последняя версия."))
				end
			end
		end

		imgui.End()
	end

	-- Стиль окна - из nyt_scoreboard.lua
	local function applyMenuStyle()
		local style = imgui.GetStyle()
		style.WindowBorderSize = 0.0
		style.WindowRounding = 10.0
		style.PopupBorderSize = 0.0
		style.PopupRounding = 10.0
		style.ChildRounding = 0.0
		style.WindowTitleAlign = imgui.ImVec2(0.5, 0.5)
		style.FrameRounding = 5.0
		style.ItemSpacing = imgui.ImVec2(10.0, 5.0)
		style.ScrollbarSize = 15.0
		style.ScrollbarRounding = 0.0
		style.GrabMinSize = 12.0      -- у scoreboard 50: ползунок перекрывал значение на себе
		style.GrabRounding = 4.0
		style.WindowPadding = imgui.ImVec2(10.0, 10.0)
		style.FramePadding = imgui.ImVec2(5.0, 3.0)  -- текст по центру высоты поля
		style.ButtonTextAlign = imgui.ImVec2(0.5, 0.5)
		style.IndentSpacing = 10.0

		local c = style.Colors
		local v = imgui.ImVec4
		c[imgui.Col.Text] = v(1.0, 1.0, 1.0, 1.0)
		c[imgui.Col.TextDisabled] = v(0.7, 0.7, 0.7, 1.0)
		c[imgui.Col.WindowBg] = v(0.1, 0.1, 0.1, 0.9)
		c[imgui.Col.ChildBg] = v(0.15, 0.15, 0.15, 0.9)
		c[imgui.Col.PopupBg] = v(0.1, 0.1, 0.1, 0.9)
		c[imgui.Col.Border] = v(0.5, 0.5, 0.5, 1.0)
		c[imgui.Col.FrameBg] = v(0.15, 0.15, 0.15, 0.9)
		c[imgui.Col.FrameBgHovered] = v(0.15, 0.15, 0.15, 0.9)
		c[imgui.Col.FrameBgActive] = v(0.15, 0.15, 0.15, 0.9)
		c[imgui.Col.CheckMark] = v(0.5, 0.0, 0.0, 1.0)
		c[imgui.Col.SliderGrab] = v(0.5, 0.0, 0.0, 1.0)
		c[imgui.Col.SliderGrabActive] = v(0.7, 0.2, 0.2, 0.9)
		c[imgui.Col.Button] = v(0.25, 0.25, 0.25, 1.0)
		c[imgui.Col.ButtonHovered] = v(0.6, 0.1, 0.1, 0.9)
		c[imgui.Col.ButtonActive] = v(0.7, 0.2, 0.2, 0.9)
		c[imgui.Col.Header] = v(0.5, 0.0, 0.0, 1.0)
		c[imgui.Col.HeaderHovered] = v(0.6, 0.1, 0.1, 0.9)
		c[imgui.Col.HeaderActive] = v(0.7, 0.2, 0.2, 0.9)
		c[imgui.Col.Separator] = v(0.5, 0.0, 0.0, 1.0)
		c[imgui.Col.SeparatorHovered] = v(0.6, 0.1, 0.1, 0.9)
		c[imgui.Col.SeparatorActive] = v(0.7, 0.2, 0.2, 0.9)
	end

	function initMenu()
		local ok, lib = pcall(require, "mimgui")
		if not ok then
			log("menu unavailable: no mimgui (%s)", tostring(lib))
			return
		end
		imgui = lib
		menuOpen = imgui.new.bool(false)
		boolBuf = imgui.new.bool(false)
		intBuf = imgui.new.int(0)
		floatBuf = imgui.new.float(0)
		colorBuf = imgui.new.float[3]()

		imgui.OnInitialize(function()
			applyMenuStyle()
			-- Основной шрифт mimgui уже trebucbd 14 с кириллицей; заголовок - он же, 18
			local fonts = imgui.GetIO().Fonts
			menuFont = fonts:AddFontFromFileTTF(getFolderPath(0x14) .. "\\trebucbd.ttf", 18, nil, fonts:GetGlyphRangesCyrillic())
		end)
		imgui.OnFrame(function() return menuOpen[0] end, drawMenu)
	end

	function toggleMenu()
		if not imgui then
			chat("Меню недоступно: установите " .. hl("mimgui") .. " в moonloader/lib.")
			return
		end
		menuOpen[0] = not menuOpen[0]
	end
end

------------------------------------------------------------------------------------------
-- События MoonLoader
------------------------------------------------------------------------------------------

local tracersCommand = false
local menuCommand = false

local function toggleTracers()
	tracersEnabled = not tracersEnabled
	setConfig("tracers", tracersEnabled and 1 or 0)
	tracers = {}
	chat("Трассера выстрелов " .. hl(tracersEnabled and "включены" or "отключены") .. ".")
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
	if menuCommand then
		sampUnregisterChatCommand("sfrp")
		menuCommand = false
	end
	if menuOpen then
		menuOpen[0] = false
	end
end

local function handlePacket(bs)
	raknetBitStreamSetReadOffset(bs, 8)
	local id = raknetBitStreamReadInt32(bs)

	if id == ID_HELLO then
		raknetBitStreamReadInt16(bs)
		serverFeatures = bit.band(raknetBitStreamReadInt32(bs), features())
		tracersEnabled = has(F_TRACERS) and cfg.tracers == 1
		if has(F_TRACERS) and not tracersCommand then
			tracersCommand = sampRegisterChatCommand("tracers", toggleTracers)
		end
		-- Снег и меню - тоже только на сервере с поддержкой (на чужом скрипт ничего не рисует)
		if serverFeatures ~= 0 and not menuCommand then
			menuCommand = sampRegisterChatCommand("sfrp", toggleMenu)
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

local joined = false             -- пришёл InitGame: представиться заново

function onReceiveRpc(id, bs)
	if id == RPC_INIT_GAME then
		joined = true
		return
	end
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
		hideRain(false)
		if cfgDirtyAt then
			saveConfig()
		end
	end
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
	loadConfig()
	applySnowSeason()
	initMenu()
	local started = localClock()
	local versionChecked = false
	local updateNotified = false

	local wasConnected = false
	local infoAt                -- когда написать в чат о скрипте (после входа)
	local lastTick = localClock()
	local resumeUntil = 0
	local nextHandling = 0

	while true do
		wait(0)

		local ok, err = pcall(function()
			local now = localClock()

			-- Свёрнуто / пауза / большой разрыв кадров (ALT+TAB) - ждём и не трогаем память
			if reloadPending then
				reloadPending = false
				thisScript():reload()
				return
			end
			if cfgDirtyAt and now - cfgDirtyAt > CONFIG_SAVE_DELAY then
				saveConfig()
			end

			local paused = isPaused()
			if paused or now - lastTick > GAP_AS_PAUSE then
				resumeUntil = now + RESUME_GRACE
			end
			lastTick = now

			-- GAMESTATE_CONNECTED = 3: (пере)подключились - представляемся серверу.
			-- До проверки паузы: вход почти всегда даёт разрыв кадров (загрузка), и приветствие
			-- уходило на 2 с позже (а при свёрнутой игре - пока её не развернут). Короткое
			-- переподключение внутри такой паузы не замечалось вовсе - отсюда и InitGame.
			local connected = sampGetGamestate() == 3
			if wasConnected and not connected then
				detachAll()
				clearTint()
			end
			if connected and (not wasConnected or joined) then
				joined = false
				detachAll()
				entries = {}
				resetSession()
				sendHello()
				infoAt = now + INFO_DELAY
			end
			wasConnected = connected
			hideRain(connected and serverFeatures ~= 0 and cfg.mode ~= SNOW_OFF)

			if paused or now < resumeUntil then
				return
			end

			if not connected then
				return
			end

			if not versionChecked and cfg.check_updates == 1 and now - started >= VERSION_CHECK_DELAY then
				versionChecked = true
				checkVersion()
			end
			if infoAt and now >= infoAt then
				infoAt = nil
				if serverFeatures ~= 0 and cfg.join_info == 1 then
					chat(string.format("Скрипт %s | Версия: %s | Настройки: %s", hl("master-script"), hl(VERSION), hl("/sfrp")))
				end
			end
			-- Только на нашем сервере (он ответил на приветствие)
			if updateVersion and not updateNotified and serverFeatures ~= 0 then
				updateNotified = true
				chat(string.format("Вышла новая версия: %s (у вас %s) | Обновить: %s", hl(updateVersion), hl(VERSION), hl("/sfrp")))
			end

			updateTyping()
			drawTyping()
			updateTint()
			if tracersEnabled then
				drawTracers()
			end
			if serverFeatures ~= 0 then
				drawSnow()
			end

			if cfg.sync_handling == 1 and now >= nextHandling then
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
