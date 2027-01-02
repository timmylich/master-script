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
local VERSION = "1.8.0"
local VERSION_URL = "https://raw.githubusercontent.com/timmylich/master-script/main/version.txt"
local DOWNLOAD_SITE = "dl.sf-rp.com"
local VERSION_CHECK_DELAY = 30.0
local INFO_DELAY = 30.0         -- с после входа: сообщение о скрипте и /bwp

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
	int RemoveDirectoryA(const char* lpPathName);
	unsigned long __stdcall GetCurrentThreadId();
	int __stdcall CryptHashCertificate(uintptr_t, unsigned long, unsigned long, const unsigned char*, unsigned long, unsigned char*, unsigned long*);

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
local F_SKINS = 16                  -- загружаемые скины (пакеты 1006-1008)

-- Без MoonAdditions тонировку не заявляем: сервер покажет игроку окно "как установить"
local function features()
	return F_TYPING + F_TRACERS + F_HANDLING + (mad and F_TINT or 0) + F_SKINS + 64 + 32 -- 32 - маппинг (Skins.maps.FEATURE)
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

-- BW-P, assets/tokens/tokens.json. RGB для SA-MP, в mimgui переводим при инициализации.
local UI = {
	bg = 0x161616, panel = 0x1E1E1E, field = 0x212121, raised = 0x262626,
	line = 0x2C2C2C, strong = 0x3A3A3A, off = 0x424242, faint = 0x737373,
	text = 0xFFFFFF, body = 0xE8E8E8, muted = 0xA3A3A3, primaryHover = 0xFFF4E5,
	accent = 0xF8A42A, hover = 0xFFB94F, press = 0xE08F17, soft = 0xFFC873,
	success = 0x96C23A, danger = 0xD32F36, dangerHover = 0xB91C1C,
}
UI.highlight = string.format("{%06X}", UI.accent)
UI.normal = string.format("{%06X}", UI.body)
UI.prefix = "[BW-P]" .. UI.normal .. " "

local function hl(s)
	return UI.highlight .. s .. UI.normal
end

local function chat(text)
	sampAddChatMessage(UI.prefix .. text, UI.accent)
end

-- История версий для /bwp и окна после обновления: { версия, дата, изменения... }, новые сверху.
-- Символы - только те, что знает u8() в меню: без кавычек-ёлочек и многоточия одним знаком
UI.changelog = {
	{ "1.8.0", "02.01.2027",
		"FastSS: галочка «РП чаты» — речь, /me, /do, рация и телефон. Раньше их прятал фильтр «Сервер и клиент».",
		"FastSS: длинные строки в узкой рамке переносятся или уменьшают шрифт, на выбор.",
		"FastSS: если снимок не удаётся, скрипт пробует другие способы и объясняет причину.",
		"FastSS: меню скрытых строк Chat++ больше не появляется поверх рамки.",
		"При зажатой F10 и в FastSS скрыты значок «печатает» и надпись AFK.",
		"В настройках можно нажать на число и ввести своё." },
	{ "1.7.0", "29.12.2026",
		"Меню открывается командой /bwp. Прежние /sfrp и /hudedit тоже работают.",
		"История обновлений в /bwp и окно с изменениями после обновления.",
		"Меню больше не требует ставить mimgui вручную: скрипт скачает его сам.",
		"FastSS показывает, в какую папку сохраняются снимки.",
		"Транспорт игроков: исправлено снятие модели с машины, из-за него игра могла закрыться с ошибкой.",
		"Транспорт игроков: открывающиеся фары с отрицательным углом больше не крутятся по кругу.",
		"Проверка обновлений и загрузка файлов больше не срываются из-за чтения недописанного файла.",
		"Если обновление не скачалось, кнопку можно нажать ещё раз.",
		"Маппинг: сообщение о загрузке приходит, только когда скачано всё." },
	{ "1.6.0", "28.12.2026",
		"Вид от первого лица: ещё один шаг камеры на V, пешком и в машине.",
		"Маппинг игроков: паки с коллизией.",
		"FastSS: клавиши можно поменять, они работают и при открытых меню." },
	{ "1.5.0", "23.12.2026",
		"FastSS: снимки с чатом, рамка, фильтры чата и свободная камера.",
		"Новый дизайн меню.",
		"Обновление скрипта ждёт конца загрузок и больше не роняет MoonLoader." },
	{ "1.4.0", "15.12.2026",
		"Транспорт игроков: свои модели машин, открывающиеся фары и свет." },
	{ "1.3.0", "04.12.2026",
		"Маппинг игроков: свои модели и текстуры карты." },
	{ "1.2.3", "27.11.2026",
		"Исправлено падение игры из-за скинов игроков." },
	{ "1.2.2", "27.11.2026",
		"Исправлен запуск скрипта." },
	{ "1.2.1", "27.11.2026",
		"Скины игроков хранятся в modloader\\sfrp-skins, исправлена их загрузка." },
	{ "1.2.0", "27.11.2026",
		"Скины игроков: свои модели, загруженные на сайте." },
	{ "1.1.0", "23.11.2026",
		"Снег.",
		"Меню /sfrp с настройками.",
		"Обновление скрипта прямо из игры.",
		"Трассера не пропадают при повороте камеры." },
	{ "1.0.0", "11.11.2026",
		"Первая версия: значок набора текста, трассера выстрелов, handling и тонировка из СТО." },
}
assert(UI.changelog[1][1] == VERSION, "changelog: no entry for " .. VERSION)

------------------------------------------------------------------------------------------
-- Настройки игрока: moonloader/config/sfrp.ini, строки key=value. Меняются в /bwp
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
	seen_version = { 0, 0, 1e9 },           -- versionCode, изменения которой игрок уже видел (UI.showNews)
	skins_mode = { 3, 0, 3 },              -- скины игроков: 0 - выключены, 1 - качать все, 2 - только нужные, 3 - спросить
	vehicles_mode = { 2, 0, 3 },             -- транспорт игроков: отключается в /bwp
	maps_mode = { 2, 0, 2 },                -- маппинг игроков: 0 - выключен, 1 - качать и показывать, 2 - спросить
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
		setConfig("seen_version", versionCode(VERSION)) -- первая установка, а не обновление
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

	renderDrawBox(l - 1, t - 1, w + 2, h + 2, 0xFF000000 + UI.bg)
	renderDrawBox(l, t, w, h, 0xFF000000 + UI.body)
	for row = 0, 1 do
		for i = 0, 4 do
			renderDrawBox(l + 1 + i * 3, t + 1 + row * 3, 2, 2, 0xFF000000 + UI.field)
		end
	end
	renderDrawBox(l + 4, t + 7, 7, 2, 0xFF000000 + UI.field)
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

-- Метка "[AFK] N секунд" приходит с сервера 3D-текстом игрока. Пока hidden, её дальность показа 0.
-- Пул samp.dll 0.3.7 (+1180, +1340): 2048 записей по 29 байт, затем признаки занятости int[2048].
-- В записи: +0 текст, +14h дальность, +19h игрок. Сервер обновил метку - дальность снова его
function UI.hideAfk(hidden)
	local saved = UI.afk
	if not hidden and not saved then return end
	local ptr = sampGetTextlabelPoolPtr and sampGetTextlabelPoolPtr() or 0
	if ptr == 0 or not isMemoryOk(ptr, 0x10800) then
		UI.afk = nil
		return
	end
	local pool = ffi.cast("uint8_t*", ptr)
	local used = ffi.cast("int32_t*", pool + 0xE800)
	local function range(id)
		local label = pool + id * 0x1D
		local text = ffi.cast("uint32_t*", label)[0]
		if used[id] ~= 0 and text ~= 0 and ffi.cast("uint16_t*", label + 0x19)[0] ~= 0xFFFF
			and ffi.cast("uint32_t*", ffi.cast("uintptr_t", text))[0] == 0x4B46415B then -- "[AFK"
			return ffi.cast("float*", label + 0x14)
		end
	end
	if hidden then
		UI.afk = saved or {}
		for id = 0, 2047 do
			local r = used[id] ~= 0 and range(id)
			if r and r[0] ~= 0 then UI.afk[id], r[0] = r[0], 0 end
		end
	else
		for id, distance in pairs(saved) do
			local r = range(id)
			if r and r[0] == 0 then r[0] = distance end
		end
		UI.afk = nil
	end
end

local function drawTyping(hidden)
	if hidden or cfg.show_typing == 0 or next(typing) == nil then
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
local TRACER_TEXT = 0xFF000000 + UI.text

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

	return ptr, getCarModel(handle), handle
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
local Skins = { manifestVersion = 0, total = 0, have = 0, missingBytes = 0, downloading = 0, loaded = 0 }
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

	function Skins.textureName(material) -- RpMaterial*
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
	function Skins.clearVehicleGlass(geo)
		local g = ffi.cast("uint32_t*", geo)
		overLightsCache[string.format("%X:%X:%X:%d", geo, g[11], g[8], g[4])] = nil
	end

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
			isLight[i] = mats[i] ~= 0 and Skins.textureName(mats[i]):find("light", 1, true) ~= nil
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
		return a < 255 and math.abs(r - g) < 16 and math.abs(g - b) < 16 and Skins.textureName(material) == "vehiclegeneric256"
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
		local k = cfg.snow_size / 100  -- размер из /bwp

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
-- Обновление - только по кнопке в /bwp. Скачанный файл проверяем (компилируется, в нём
-- версия из version.txt), старый остаётся рядом как sfrp.lua.bak, скрипт перезапускается.
-- MoonAdditions.dll не обновляется: библиотека загружена в игру.
------------------------------------------------------------------------------------------

local SCRIPT_URL = "https://raw.githubusercontent.com/timmylich/master-script/main/sfrp.lua"
local UPDATE_TIMEOUT = 30.0     -- с: скачивание не закончилось - можно нажать ещё раз

local updateVersion             -- новая версия на GitHub; nil - нет или не проверяли
local updateChecked = false     -- проверили, новее нет
local updateStarted             -- localClock() начала скачивания; nil - не качаем
local updateReady               -- скачанный файл: ставим и перезапускаемся из main, когда нет загрузок

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local text = f:read("*a")
	f:close()
	return text
end

-- Необязательные файлы для установки одним sfrp.lua. У загруженного меню
-- атлас уже собран: новые шрифты подхватятся при следующем запуске.
UI.fontDir = getWorkingDirectory() .. "\\resource\\sfrp\\fonts\\"
UI.files = {
	["Manrope-Medium.ttf"] = "bb7d84661f1b158f7f6bf55b7379d9dc604450577324d3f388cdc82ec1901154",
	["Manrope-Bold.ttf"] = "f364619d422da7a1f6932530d7d85427086f752d3e68c4bedb497380c7ce7966",
	["Manrope-OFL.txt"] = "58172e0c0fac2cda8a37b348164bb55e44b0e69051e557e92b1d3f6910141f7b",
}

-- mimgui 1.7.0 (THE-FYP, MIT) - копия официального выпуска, lib/mimgui в репозитории
UI.mimgui = {
	["cdefs.lua"] = "8e5d3488f23c446a6a8a61b6b0ecc25cc38f326257b14801023bfad3bf650a7e",
	["cimguidx9.dll"] = "1a7a059974c33095edc2f2da880d7c79c99d7e3b3c189e2f51036bb7e519d88b",
	["dx9.lua"] = "32904fdf0d1c8ecf6842df2c6feac94545cdf1c98631e174f0ccd50f37185f38",
	["imgui.lua"] = "dac0e8cad50f766f8284a6bfeccb9ce275aa809d842e90ce81de52991cd87e9a",
	["init.lua"] = "9df73262d77abce0970d409f599e1bd02cecbeb8bd1629027796d74454ed3efd",
}

function UI.verified(path, name)
	local file = io.open(path, "rb")
	if not file then return false end
	local data = file:read(1024 * 1024 + 1)
	file:close()
	if not data or #data > 1024 * 1024 then return false end
	if name == "Manrope-OFL.txt" then data = data:gsub("\r\n", "\n") end
	local ok, crypt = pcall(ffi.load, "crypt32")
	local digest, size = ffi.new("uint8_t[32]"), ffi.new("unsigned long[1]", 32)
	if not ok or crypt.CryptHashCertificate(0, 0x800c, 0, data, #data, digest, size) == 0 then return false end
	local hex = ffi.string(digest, 32):gsub(".", function(c) return string.format("%02x", c:byte()) end)
	return hex == (UI.files[name] or UI.mimgui[name])
end

-- Колбэк загрузки, пришедший в уже выгруженный скрипт, роняет MoonLoader. Поэтому:
-- первые секунды ничего не качаем (AutoReboot и подобные перезапускают скрипт второй раз
-- сразу после замены файла), а перед своим перезапуском прерываем загрузки и ждём их конца.
UI.queue, UI.active, UI.startedAt, UI.endedAt = {}, {}, localClock(), 0

function UI.download(url, path, callback)
	UI.queue[#UI.queue + 1] = { url = url, path = path, callback = callback }
end

function UI.pumpDownloads(now)
	if updateReady or #UI.queue == 0 or now - UI.startedAt < 5 then
		return
	end
	local jobs = UI.queue
	UI.queue = {}
	for _, job in ipairs(jobs) do
		UI.active[job] = true
		downloadUrlToFile(job.url, job.path, function(id, status)
			local stop = updateReady and updateReady.path ~= job.path
			local final = status == dlstatus.STATUSEX_ENDDOWNLOAD
			if stop or final then
				UI.active[job] = nil
				UI.endedAt = localClock()
			end
			if stop then
				return false        -- прервать загрузку
			end
			-- ENDDOWNLOADDATA бывает раньше, чем файл дописан: отдаём его, только когда загрузка закончилась
			if status == dlstatus.STATUS_ENDDOWNLOADDATA then
				job.done = true
				return
			end
			if final and job.done then
				job.callback(id, dlstatus.STATUS_ENDDOWNLOADDATA)
			end
			return job.callback(id, status)
		end)
	end
end

function UI.updateFonts()
	if UI.checkedFonts then return end
	UI.checkedFonts = true
	local prepared = false
	local url = SCRIPT_URL:gsub("sfrp%.lua$", "resource/sfrp/fonts/")
	for name in pairs(UI.files) do
		local path = UI.fontDir .. name
		if not doesFileExist(path) then
			if not prepared then
				createDirectory(getWorkingDirectory() .. "\\resource")
				createDirectory(getWorkingDirectory() .. "\\resource\\sfrp")
				createDirectory(UI.fontDir)
				prepared = true
			end
			local tmp = path .. ".part"
			os.remove(tmp)
			UI.download(url .. name, tmp, function(_, status)
				if status == dlstatus.STATUS_ENDDOWNLOADDATA then
					if UI.verified(tmp, name) then os.rename(tmp, path) else os.remove(tmp) end
				end
			end)
		end
	end
end

local function checkVersion()
	local path = os.getenv("TEMP") .. "\\sfrp-version.txt"
	os.remove(path)
	-- ?t= - мимо кэша WinINet
	UI.download(VERSION_URL .. "?t=" .. os.time(), path, function(_, status)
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
			if latest == VERSION and serverFeatures ~= 0 then UI.updateFonts() end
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
	if updateReady or not updateVersion or (updateStarted and localClock() - updateStarted < UPDATE_TIMEOUT) then
		return
	end
	local expected = updateVersion
	local path = os.getenv("TEMP") .. "\\sfrp-update.lua"
	os.remove(path)
	updateStarted = localClock()
	chat("Скачиваю версию " .. hl(expected) .. "...")
	UI.download(SCRIPT_URL .. "?t=" .. os.time(), path, function(_, status)
		if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then
			return
		end
		if not updateReady then
			updateReady = { path = path, expected = expected, at = localClock() }
		end
	end)
end

-- Из main: поток загрузки к этому моменту уже закончил работу
function UI.finishUpdate(now)
	local update = updateReady
	local busy = next(UI.active) ~= nil
	if busy and now - update.at < 60 or not busy and now - UI.endedAt < 1 then
		return
	end
	local err = busy and "не закончились другие загрузки" or installUpdate(update.path, update.expected)
	os.remove(update.path)
	updateReady, updateStarted = nil, nil
	if err then
		chat("Обновить не удалось: " .. err .. ". Скачать вручную: " .. hl(DOWNLOAD_SITE))
		return
	end
	updateVersion = nil
	chat("Скрипт обновлён до версии " .. hl(update.expected) .. ", перезапускаю.")
	thisScript():reload()
	return true
end

------------------------------------------------------------------------------------------
-- Загружаемые скины игроков (php-api docs/guides/skins.md): сервер шлёт 1006 "у игрока свой
-- скин", файлы лежат на dl.sf-rp.com/skins (manifest.json). Номер скина (20001+) - номер в
-- системе; в движке модель кладётся в свободный слот < 20000 (выше - TXD и ресурсы стриминга).
--
-- Модель: копия CPedModelInfo дублирующего скина (тот же класс, голос и свойства - как у
-- скина "голоса"), свой слот TXD, кламп читается штатным RpClumpStreamRead. Педу подменяется
-- модель, пока у него стоит дублирующая; сервер сменил скин - модель снова чужая, не трогаем.
-- Ничего не выгружаем до выхода из игры: память - только под скины, которые встретились.
-- Адреса - GTA SA 1.0 US (gta-reversed / plugin-sdk).
------------------------------------------------------------------------------------------

local ID_SKIN = 1006            -- s->c: u16 игрок, u32 скин (0 - снят), u16 ревизия, u16 дублирующий, u16 анимации, u16 голос
local ID_SKIN_MANIFEST = 1007   -- s->c: u32 номер манифеста
local ID_SKIN_STATE = 1008      -- c->s: u32 номер манифеста, u16 всего, u16 скачано, u8 режим
-- Режим (cfg.skins_mode): 0 - выключены, 1 - качать всё, 2 - только когда скин надет рядом, 3 - спросить
local SKINS_OFF, SKINS_ALL, SKINS_NEEDED, SKINS_ASK = 0, 1, 2, 3
local SKINS_MODES = { [SKINS_ASK] = "Спрашивать", [SKINS_ALL] = "Скачивать все", [SKINS_NEEDED] = "Только нужные (рядом)", [SKINS_OFF] = "Выключены" }

do
	local MANIFEST_URL = "https://" .. DOWNLOAD_SITE .. "/skins/manifest.json"
	-- Скачанные DFF/TXD - в modloader\sfrp-skins; без ModLoader (CACHE = nil) скины не качаются.
	-- Загружает модели сам скрипт. Поля Skins, а не локальные: у главной функции файла не больше
	-- 200 локальных (LuaJIT)
	Skins.MODLOADER = getGameDirectory() .. "\\modloader\\"
	Skins.MODLOADER_CACHE = Skins.MODLOADER .. "sfrp-skins\\"
	Skins.modloaderNotified = false
	local CACHE
	local MAX_LOADED = 64           -- моделей за сессию (память не освобождаем)
	local DOWNLOAD_TIMEOUT = 60.0
	local DIALOG_ID = 32541
	local SLOT_FROM, SLOT_TO = 18600, 12000 -- где искать свободные номера моделей (вниз)
	local ANIM_MAN = 118            -- группа "man" в чистой игре; сдвиг сверяем по скину 7

	local MODEL_INFO_PTRS = 0xA9B0C8
	local STREAMING_INFO = 0x8E4CC0 -- CStreamingInfo[26316], 0x14 байт, m_nLoadState +0x10
	local PED_INFO_SIZE = 0x48
	local MI_TXD, MI_REFS, MI_RWOBJECT, MI_HITCOL, MI_ANIM = 0xA, 0x8, 0x1C, 0x38, 0x24

	local AddTxdSlot = ffi.cast("int(__cdecl*)(const char*)", 0x731C80)
	local LoadTxd = ffi.cast("bool(__cdecl*)(int, const char*)", 0x7320B0)
	local AddTxdRef = ffi.cast("void(__cdecl*)(int)", 0x731A00)
	local PushCurrentTxd = ffi.cast("void(__cdecl*)(void)", 0x7316A0)
	local PopCurrentTxd = ffi.cast("void(__cdecl*)(void)", 0x7316B0)
	local SetCurrentTxd = ffi.cast("void(__cdecl*)(int)", 0x7319C0)
	local RwStreamOpen = ffi.cast("void*(__cdecl*)(int, int, const char*)", 0x7ECEF0)
	local RwStreamClose = ffi.cast("int(__cdecl*)(void*, void*)", 0x7ECE20)
	local RwStreamFindChunk = ffi.cast("int(__cdecl*)(void*, unsigned int, unsigned int*, unsigned int*)", 0x7ED2D0)
	local RpClumpStreamRead = ffi.cast("void*(__cdecl*)(void*)", 0x74B420)
	local PedModelInfoSetClump = ffi.cast("void(__thiscall*)(void*, void*)", 0x4C7340)

	local manifest = {}             -- id -> запись манифеста
	local assigned = {}             -- игрок -> { id, rev, base, anim, voice }
	local models = {}               -- "id_rev" -> номер модели в движке; false - не вышло
	local queue = {}                -- "id_rev" -> true (скачать)
	local active = {}               -- "id_rev" -> { started }
	local animShift
	local prompted = false
	local reported = ""

	local function key(id, rev)
		return id .. "_" .. rev
	end

	local function fileSize(path)
		local f = io.open(path, "rb")
		if not f then
			return -1
		end
		local size = f:seek("end")
		f:close()
		return size
	end

	local function cached(e)
		return CACHE ~= nil and fileSize(CACHE .. e.pc.dff.f) == e.pc.dff.s and fileSize(CACHE .. e.pc.txd.f) == e.pc.txd.s
	end

	function Skins.pickStore()
		CACHE = doesDirectoryExist(Skins.MODLOADER) and Skins.MODLOADER_CACHE or nil
		if CACHE then
			createDirectory(CACHE)
		end
	end

	function Skins.hasModloader()
		return doesDirectoryExist(Skins.MODLOADER)
	end

	local function readPtr(address)
		return memory.getuint32(address, false)
	end

	local function report()
		if not has(F_SKINS) then
			return
		end
		local state = Skins.manifestVersion .. "/" .. Skins.total .. "/" .. Skins.have .. "/" .. cfg.skins_mode
		if state == reported then
			return
		end
		reported = state
		send(ID_SKIN_STATE, function(bs)
			raknetBitStreamWriteInt32(bs, Skins.manifestVersion)
			raknetBitStreamWriteInt16(bs, math.min(Skins.total, 65535))
			raknetBitStreamWriteInt16(bs, math.min(Skins.have, 65535))
			raknetBitStreamWriteInt8(bs, cfg.skins_mode)
		end)
	end

	local function recount()
		local total, have, missing = 0, 0, 0
		for _, e in pairs(manifest) do
			total = total + 1
			if cached(e) then
				have = have + 1
			else
				missing = missing + e.pc.dff.s + e.pc.txd.s
			end
		end
		Skins.total, Skins.have, Skins.missingBytes = total, have, missing
	end

	-- Удалить из кэша то, чего нет в манифесте (старые ревизии и удалённые скины)
	local function cleanCache(directory, entries)
		local keep = {}
		for _, e in pairs(entries) do
			keep[e.pc.dff.f:lower()] = true
			keep[e.pc.txd.f:lower()] = true
		end
		if not directory then
			return
		end
		local handle, name = findFirstFile(directory .. "*.*")
		while handle and name do
			if name:match("^%d+_%d+%.%a+$") and not keep[name:lower()] then
				os.remove(directory .. name)
			end
			name = findNextFile(handle)
		end
		if handle then
			findClose(handle)
		end
	end

	local function queueSkin(e)
		if CACHE and not cached(e) then
			queue[key(e.id, e.rev)] = true
		end
	end

	function Skins.downloadAll()
		for _, e in pairs(manifest) do
			queueSkin(e)
		end
	end

	-- Скачать файл: во временный, по окончании - проверить размер и переименовать
	local function download(file, size, done)
		local tmp = CACHE .. file .. ".part"
		os.remove(tmp)
		UI.download("https://" .. DOWNLOAD_SITE .. "/skins/" .. file, tmp, function(_, status)
			if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then
				return
			end
			if fileSize(tmp) == size then
				os.remove(CACHE .. file)
				os.rename(tmp, CACHE .. file)
				done(true)
			else
				os.remove(tmp)
				done(false)
			end
		end)
	end

	local function startDownloads(now)
		for k in pairs(queue) do
			if Skins.downloading >= 2 then
				return
			end
			queue[k] = nil
			local id = tonumber(k:match("^(%d+)_"))
			local e = manifest[id]
			if e and key(e.id, e.rev) == k and not cached(e) and not active[k] then
				local a = { started = now, left = 2 }
				active[k] = a
				Skins.downloading = Skins.downloading + 1
				local function part(ok)
					if active[k] ~= a then
						return              -- не уложилась в DOWNLOAD_TIMEOUT, файл уже качается заново
					end
					a.left = a.left - 1
					if not ok then
						log("skin %s: download failed", k)
					end
					if a.left == 0 then
						active[k] = nil
						Skins.downloading = Skins.downloading - 1
						recount()
						report()
					end
				end
				download(e.pc.dff.f, e.pc.dff.s, part)
				download(e.pc.txd.f, e.pc.txd.s, part)
			end
		end
	end

	local function readManifest(path)
		local text = readFile(path)
		os.remove(path)
		local ok, data = pcall(decodeJson, text or "")
		if not ok or type(data) ~= "table" or type(data.skins) ~= "table" then
			log("skins: bad manifest")
			return
		end
		manifest = {}
		for _, e in ipairs(data.skins) do
			if type(e) == "table" and tonumber(e.id) and e.pc and e.pc.dff and e.pc.txd
				and tostring(e.pc.dff.f):match("^%d+_%d+%.dff$") and tostring(e.pc.txd.f):match("^%d+_%d+%.txd$") then
				manifest[tonumber(e.id)] = e
			end
		end
		Skins.manifestVersion = tonumber(data.v) or Skins.manifestVersion
		Skins.pickStore()
		cleanCache(CACHE, manifest)
		recount()
		if cfg.skins_mode == SKINS_ALL then
			Skins.downloadAll()
		end
		report()
	end

	function Skins.fetchManifest()
		local path = os.getenv("TEMP") .. "\\sfrp-skins.json"
		os.remove(path)
		UI.download(MANIFEST_URL .. "?v=" .. Skins.manifestVersion .. "&t=" .. os.time(), path, function(_, status)
			if status == dlstatus.STATUS_ENDDOWNLOADDATA then
				Skins.pendingManifest = path
			end
		end)
	end

	-- Свободный номер модели: нет CBaseModelInfo и пустая запись стриминга
	local function freeSlot()
		for i = SLOT_FROM, SLOT_TO, -1 do
			if readPtr(MODEL_INFO_PTRS + i * 4) == 0 then
				local info = STREAMING_INFO + i * 0x14
				if memory.getuint32(info + 8, false) == 0 and memory.getuint32(info + 0xC, false) == 0 and memory.getuint8(info + 0x10, false) == 0 then
					return i
				end
			end
		end
		return nil
	end

	local function animGroup(anim)
		if not animShift then
			local male = readPtr(MODEL_INFO_PTRS + 7 * 4)
			animShift = male ~= 0 and memory.getint32(male + MI_ANIM, false) - ANIM_MAN or 0
			if math.abs(animShift) > 50 then
				animShift = 0
			end
		end
		return anim + animShift
	end

	-- Загрузить модель скина в движок; номер модели или nil
	local function loadModel(e, a)
		local k = key(e.id, e.rev)
		if models[k] ~= nil then
			return models[k] or nil
		end
		if Skins.loaded >= MAX_LOADED or not cached(e) then
			return nil
		end
		models[k] = false
		local base = readPtr(MODEL_INFO_PTRS + a.base * 4)
		local voice = readPtr(MODEL_INFO_PTRS + (a.voice > 0 and a.voice or a.base) * 4)
		local slot = freeSlot()
		if base == 0 or voice == 0 or not slot then
			log("skin %s: no base model info or free slot", k)
			return nil
		end

		local txd = AddTxdSlot("sfskin" .. e.id)
		if txd < 0 or not LoadTxd(txd, CACHE .. e.pc.txd.f) then
			log("skin %s: txd failed", k)
			return nil
		end
		AddTxdRef(txd)

		local stream = RwStreamOpen(2, 1, CACHE .. e.pc.dff.f) -- rwSTREAMFILENAME, rwSTREAMREAD
		if stream == nil then
			log("skin %s: dff open failed", k)
			return nil
		end
		local clump = nil
		if RwStreamFindChunk(stream, 0x10, nil, nil) ~= 0 then
			PushCurrentTxd()
			SetCurrentTxd(txd)
			clump = RpClumpStreamRead(stream)
			PopCurrentTxd()
		end
		RwStreamClose(stream, nil)
		if clump == nil then
			log("skin %s: clump read failed", k)
			return nil
		end

		-- Своя CPedModelInfo: копия дублирующего скина, свойства педа - от скина голоса.
		-- Память - VirtualAlloc: её не освободит ни MoonLoader (allocateMemory), ни сборщик мусора Lua,
		-- а игра держит указатель до выхода. (ffi.C.malloc в LuaJIT MoonLoader не находится.)
		local mem = ffi.C.VirtualAlloc(nil, 0x1000, 0x3000, 0x04) -- MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE
		local address = mem ~= nil and tonumber(ffi.cast("uintptr_t", mem)) or 0
		if address == 0 then
			log("skin %s: no memory", k)
			return nil
		end
		local info = ffi.cast("uint8_t*", address)
		ffi.copy(info, ffi.cast("void*", base), PED_INFO_SIZE)
		ffi.copy(info + 0x28, ffi.cast("uint8_t*", voice) + 0x28, PED_INFO_SIZE - 0x28)
		memory.setint16(address + MI_REFS, 0, false)
		memory.setint16(address + MI_TXD, txd, false)
		memory.setuint32(address + MI_RWOBJECT, 0, false)
		memory.setuint32(address + MI_HITCOL, 0, false) -- хит-модель создаётся своя
		memory.setint32(address + MI_ANIM, animGroup(a.anim), false)
		PedModelInfoSetClump(info, clump)

		-- Стриминг считает модель загруженной и не трогает её
		local stInfo = STREAMING_INFO + slot * 0x14
		memory.setuint16(stInfo, 0xFFFF, false)
		memory.setuint16(stInfo + 2, 0xFFFF, false)
		memory.setuint8(stInfo + 6, 0x0A, false) -- GAME_REQUIRED | KEEP_IN_MEMORY
		memory.setuint8(stInfo + 0x10, 1, false)
		local txdInfo = STREAMING_INFO + (20000 + txd) * 0x14
		if memory.getuint8(txdInfo + 0x10, false) == 0 then
			memory.setuint8(txdInfo + 6, 0x0A, false)
			memory.setuint8(txdInfo + 0x10, 1, false)
		end
		memory.setuint32(MODEL_INFO_PTRS + slot * 4, address, false)

		models[k] = slot
		Skins.infos = Skins.infos or {}
		Skins.infos[slot] = { address = address, vtable = readPtr(address) }
		Skins.loaded = Skins.loaded + 1
		log("skin %s: model %d", k, slot)
		return slot
	end

	-- CEntity: vtable[5] - SetModelIndex, vtable[8] - DeleteRwObject
	local function setPedModel(ped, model)
		local ptr = getCharPointer(ped)
		if ptr == 0 then
			return
		end
		local vtable = readPtr(ptr)
		local deleteRw = ffi.cast("void(__thiscall*)(void*)", readPtr(vtable + 8 * 4))
		local setModel = ffi.cast("void(__thiscall*)(void*, int)", readPtr(vtable + 5 * 4))
		deleteRw(ffi.cast("void*", ptr))
		setModel(ffi.cast("void*", ptr), model)
	end

	local function pedOf(playerId)
		local me = select(2, sampGetPlayerIdByCharHandle(PLAYER_PED))
		if playerId == me then
			return PLAYER_PED
		end
		local ok, ped = sampGetCharHandleBySampPlayerId(playerId)
		return ok and doesCharExist(ped) and ped or nil
	end

	function Skins.onSkin(bs)
		local playerId = raknetBitStreamReadInt16(bs)
		local id = raknetBitStreamReadInt32(bs)
		local a = { id = id, rev = raknetBitStreamReadInt16(bs), base = raknetBitStreamReadInt16(bs), anim = raknetBitStreamReadInt16(bs), voice = raknetBitStreamReadInt16(bs) }
		local old = assigned[playerId]
		if id == 0 or a.base < 1 or a.base > 311 or a.voice > 311 or a.anim < 0 or a.anim > 300 then
			assigned[playerId] = nil
			-- Снят, а модель ещё наша - вернуть дублирующую (сервер уже поставил её, но на всякий случай)
			if old and old.model then
				local ped = pedOf(playerId)
				if ped and getCharModel(ped) == old.model then
					requestModel(old.base)
					loadAllModelsNow()
					setPedModel(ped, old.base)
				end
			end
			return
		end
		assigned[playerId] = a
		local e = manifest[id]
		if (not e or e.rev ~= a.rev) and Skins.manifestVersion > 0 then
			Skins.fetchManifest() -- скин новее нашего списка
		end
		if e and cfg.skins_mode ~= SKINS_OFF then
			queueSkin(e)
		end
	end

	function Skins.onManifest(bs)
		local version = raknetBitStreamReadInt32(bs)
		if version ~= Skins.manifestVersion or Skins.total == 0 then
			Skins.fetchManifest()
		else
			report() -- новый сеанс: сервер ещё не знает, что скачано
		end
	end

	-- Один раз за запуск: без ModLoader скины и маппинг не скачиваются
	function Skins.notifyModloader()
		if not Skins.modloaderNotified then
			Skins.modloaderNotified = true
			chat("Скины и маппинг игроков не скачиваются: в папке игры нет " .. hl("ModLoader") .. ". Установите его и перезапустите игру.")
		end
	end

	function Skins.reset()
		assigned = {}
		queue = {}
		prompted = false
		Skins.dialogOpen = false
		reported = ""
	end

	local function prompt()
		prompted = true
		local text = string.format(UI.normal .. "На сервере есть " .. hl("%d") .. " загруженных скинов игроков (у вас скачано %d).\nСкачать недостающие: " .. hl("%.1f МБ") .. ".\n\nБез них вместо таких скинов вы увидите обычные скины GTA.\nВ " .. hl("/bwp") .. " -> Скины игроков можно выбрать: скачивать все, только те,\nчто надеты рядом, или выключить скины совсем.",
			Skins.total, Skins.have, Skins.missingBytes / 1048576)
		sampShowDialog(DIALOG_ID, UI.highlight .. "Скины игроков", text, "Скачать", "Позже", 0)
		Skins.dialogOpen = true
	end

	function Skins.process(now)
		if Skins.pendingManifest then
			local path = Skins.pendingManifest
			Skins.pendingManifest = nil
			readManifest(path)
		end
		if not has(F_SKINS) then
			return
		end
		if not CACHE and cfg.skins_mode ~= SKINS_OFF and Skins.total > 0 then
			Skins.notifyModloader()
		end
		if Skins.dialogOpen then
			local result, button = sampHasDialogRespond(DIALOG_ID)
			if result then
				Skins.dialogOpen = false
				if button == 1 then
					setConfig("skins_mode", SKINS_ALL)
					Skins.downloadAll()
					chat("Скины игроков скачиваются (" .. hl(string.format("%.1f МБ", Skins.missingBytes / 1048576)) .. "). Режим меняется в " .. hl("/bwp") .. ".")
				else
					chat("Скины игроков не скачаны. Включить: " .. hl("/bwp") .. " -> Скины игроков.")
				end
				report()
			end
		elseif CACHE and cfg.skins_mode == SKINS_ASK and not prompted and Skins.total > Skins.have and not sampIsDialogActive() and not sampIsChatInputActive() then
			prompt()
		end

		startDownloads(now)
		for k, a in pairs(active) do
			if now - a.started > DOWNLOAD_TIMEOUT then
				active[k] = nil
				Skins.downloading = math.max(0, Skins.downloading - 1)
			end
		end

		if cfg.skins_mode == SKINS_OFF then
			return
		end
		for playerId, a in pairs(assigned) do
			local ped = pedOf(playerId)
			if ped then
				local model = getCharModel(ped)
				if model == a.base then
					local e = manifest[a.id]
					if e and e.rev == a.rev then
						if cfg.skins_mode == SKINS_NEEDED or cfg.skins_mode == SKINS_ASK then
							queueSkin(e)
						end
						local okLoad, custom = pcall(loadModel, e, a)
						if not okLoad then
							log("skin %d: load error %s", a.id, tostring(custom))
							models[key(e.id, e.rev)] = false
							custom = nil
						end
						if custom then
							-- Описание модели цело (первое поле - таблица функций)? Нет - не подменяем:
							-- лучше дублирующий скин, чем падение игры при отрисовке
							local mi = Skins.infos and Skins.infos[custom]
							if mi and readPtr(MODEL_INFO_PTRS + custom * 4) == mi.address and readPtr(mi.address) == mi.vtable then
								a.model = custom
								setPedModel(ped, custom)
							else
								log("skin %d: model info %d damaged - not used", a.id, custom)
								models[key(e.id, e.rev)] = false
							end
						end
					end
				end
			end
		end
	end

	-- Режим выключили: вернуть всем дублирующие модели
	function Skins.restoreAll()
		for playerId, a in pairs(assigned) do
			local ped = pedOf(playerId)
			if ped and a.model and getCharModel(ped) == a.model then
				requestModel(a.base)
				loadAllModelsNow()
				setPedModel(ped, a.base)
			end
		end
	end

	function Skins.setMode(mode)
		setConfig("skins_mode", mode)
		if mode == SKINS_OFF then
			Skins.restoreAll()
		elseif mode == SKINS_ALL then
			Skins.downloadAll()
		end
		report()
	end

	function Skins.clearCache()
		Skins.restoreAll()
		if not CACHE then
			return
		end
		local handle, name = findFirstFile(CACHE .. "*.*")
		while handle and name do
			if name:match("^%d+_%d+%.%a+") then
				os.remove(CACHE .. name)
			end
			name = findNextFile(handle)
		end
		if handle then
			findClose(handle)
		end
		recount()
		report()
	end


	-- Транспорт: меняем геометрию и крепления только в клампе машины.
	-- Анимация, повреждения, подвеска и общая модель остаются у GTA.
	Skins.vehicles = {}
	local function initVehicles()
		local V = Skins.vehicles
		local dir = getWorkingDirectory() .. "\\resource\\sfrp\\vehicles\\"
		local url = "https://" .. DOWNLOAD_SITE .. "/vehicles/"
		local wanted, entries, applied, pending, retry = {}, {}, {}, {}, {}
		local version, loaded, refresh, serial = 0, 0, 0, 0
		local mainThread
		local bulk, prompted, dialogOpen = false, false, false
		local dialog = 32544
		V.list = {}
		local okCrypt, crypt = pcall(ffi.load, "crypt32")
		local supported = okCrypt and ffi.abi("32bit") and isMemoryOk(0x401000, 4)
			and (readPtr(0x401000) == 0x53EC8B55 or readPtr(0x401000) == 0x16197BE9) and isMemoryOk(0xB4E688, 28)
			and type(sampGetCarHandleBySampVehicleId) == "function" and type(getCarPointer) == "function"
			and type(downloadUrlToFile) == "function" and type(decodeJson) == "function"
		local function valid(path, file)
			local f = io.open(path, "rb")
			if not f then return end
			local bytes = f:read(file.s + 1)
			f:close()
			if not bytes or #bytes ~= file.s then return end
			local digest, size = ffi.new("unsigned char[16]"), ffi.new("unsigned long[1]", 16)
			if crypt.CryptHashCertificate(0, 0x8003, 0, bytes, #bytes, digest, size) == 0 or size[0] ~= 16 then return end
			local hash = {}
			for i = 0, 15 do hash[i + 1] = string.format("%02x", digest[i]) end
			if table.concat(hash) == file.h then return bytes end
		end

		-- Только формат нашего DffWriter/TxdFile. Проверяем границы и счётчики
		-- до RenderWare, передаём в поток именно проверенную копию из памяти.
		local function checkFile(bytes, kind)
			local p = ffi.cast("const uint8_t*", bytes)
			local function u32(i)
				assert(i >= 0 and i+4 <= #bytes)
				return tonumber(ffi.cast("const uint32_t*", p+i)[0])
			end
			local function chunk(i, tag, limit)
				assert(u32(i) == tag and u32(i+8) == 0x1803FFFF)
				local last = i+12+u32(i+4)
				assert(last <= limit)
				return last
			end
			assert(chunk(0, kind, #bytes) == #bytes)
			local pos = chunk(12, 1, #bytes)
			local count = u32(24)
			if kind == 0x16 then
				count = count - 0x20000
				assert(pos == 28 and count >= 1 and count <= 32)
				for i = 1, count do
					local last = chunk(pos, 0x15, #bytes)
					local stop = chunk(pos+12, 1, last)
					local t = pos+24
					assert(t+88 <= stop and u32(t) == 9 and (u32(t+76) == 0x31545844 or u32(t+76) == 0x33545844))
					local w, h = u32(t+80)%65536, math.floor(u32(t+80)/65536)
					local levels, at = p[t+85], t+88
					assert(w >= 1 and w <= 1024 and h >= 1 and h <= 1024 and levels >= 1 and levels <= 10)
					for level = 1, levels do
						local n = math.ceil(w/4)*math.ceil(h/4)*(p[t+79] == 49 and 8 or 16)
						assert(u32(at) == n)
						at, w, h = at+4+n, math.max(1,w/2), math.max(1,h/2)
					end
					assert(at == stop and chunk(stop, 3, last) == last)
					pos = last
				end
			else
				assert(pos == 36 and count >= 1 and count <= 64 and u32(28) == 0 and u32(32) == 0)
				local frames, size = u32(pos+24), u32(pos+16)
				assert(frames >= 1 and frames <= 256 and size == 4+56*frames)
				local last = chunk(pos, 14, #bytes)
				pos = chunk(pos+12, 1, last)
				for i = 1, frames do
					assert(i == 1 and u32(112) == 0xFFFFFFFF or i > 1 and u32(112+(i-1)*56) < i-1)
					assert(u32(pos+4) <= 35)
					pos = chunk(pos, 3, last)
				end
				assert(pos == last and u32(pos+24) == count)
				last = chunk(pos, 26, #bytes)
				pos = chunk(pos+12, 1, last)
				local tris, verts = 0, 0
				for i = 1, count do
					local stop = chunk(pos, 15, last)
					local st = chunk(pos+12, 1, stop)
					local fmt, nt, nv = u32(pos+24), u32(pos+28), u32(pos+32)
					local uv = math.floor(fmt/65536)
					assert((uv == 1 or uv == 2) and bit.band(fmt,0xFF12) == 0x12 and u32(pos+36) == 1)
					tris, verts = tris+nt, verts+nv
					assert(nt > 0 and tris <= 40000 and nv >= 3 and nv <= 65535 and verts <= 80000)
					assert(st == pos+64+nt*8+nv*(24+8*uv+bit.band(fmt,8)/2))
					local mats = u32(st+24)
					assert(mats > 0 and mats <= 64)
					local ext = chunk(st, 8, stop)
					assert(chunk(ext, 3, stop) == stop and chunk(ext+12, 0x50E, stop) == stop)
					local meshes, at = u32(ext+28), ext+36
					assert(u32(ext+24) == 0 and meshes >= 1 and meshes <= mats and u32(ext+32) == nt*3)
					local indices = 0
					for j = 1, meshes do
						local n = u32(at)
						assert(n > 0 and n%3 == 0 and u32(at+4) < mats and at+8+n*4 <= stop)
						at, indices = at+8, indices+n
						for k = 1, n do
							assert(u32(at) < nv)
							at = at+4
						end
					end
					assert(indices == nt*3 and at == stop)
					pos = stop
				end
				assert(pos == last)
				for i = 1, count do
					-- Atomic: Struct(кадр, геометрия, флаги) и расширение - пустое или флаг MatFX.
					local last = chunk(pos, 20, #bytes)
					assert(chunk(pos+12, 1, last) == pos+40 and u32(pos+24) < frames and u32(pos+28) < count)
					local ext = pos+40
					assert(chunk(ext, 3, last) == last)
					if ext+12 < last then assert(chunk(ext+12, 0x120, last) == last and u32(ext+16) == 4 and u32(ext+24) <= 1) end
					pos = last
				end
			end
			assert(chunk(pos, 3, #bytes) == #bytes)
			return count
		end

		local setTexture = ffi.cast("void*(__cdecl*)(void*, void*)", 0x74DBC0)
		local all = ffi.cast("void*(__cdecl*)(void*, void*, void*)", 0x749B70)
		local node = ffi.cast("const char*(__cdecl*)(void*)", 0x72FB30)
		local flags = ffi.cast("short(__cdecl*)(void*)", 0x732370)
		local clone = ffi.cast("void*(__cdecl*)(void*)", 0x749E60)
		local destroy = ffi.cast("int(__cdecl*)(void*)", 0x749DC0)
		local setGeo = ffi.cast("void*(__cdecl*)(void*, void*, unsigned int)", 0x749D40)
		local dropClump = ffi.cast("int(__cdecl*)(void*)", 0x74A310)
		local openMemory = ffi.cast("void*(__cdecl*)(int, int, const void*)", 0x7ECEF0)
		local readDict = ffi.cast("void*(__cdecl*)(void*)", 0x804C30)
		local dropDict = ffi.cast("int(__cdecl*)(void*)", 0x7F36A0)
		local getDict = ffi.cast("void*(__cdecl*)()", 0x7F3A90)
		local setDict = ffi.cast("void*(__cdecl*)(void*)", 0x7F3A70)
		local textures = ffi.cast("void*(__cdecl*)(void*, void*, void*)", 0x7F3730)
		local unlinkTexture = ffi.cast("void*(__cdecl*)(void*)", 0x7F39C0)
		local dropTexture = ffi.cast("int(__cdecl*)(void*)", 0x7F3820)
		local common = ffi.cast("void(__cdecl*)()", 0x4C75A0)
		local stopCommon = ffi.cast("void(__cdecl*)()", 0x4C75C0)
		local function addr(p) return tonumber(ffi.cast("uintptr_t", p)) end
		local function ptr(n) return ffi.cast("void*", n) end
		local function geometry(n) return readPtr(n + 0x18) end
		local collecting
		local collect = ffi.cast("void*(__cdecl*)(void*, void*)", function(a)
			collecting[#collecting + 1] = addr(a)
			return a
		end)
		local function atomics(clump)
			collecting = {}
			if all(ptr(clump), collect, nil) == nil then return {} end
			return collecting
		end
		jit.off(atomics, true)

		local function readChunk(bytes, tag, reader, mem)
			mem = mem or ffi.new("uintptr_t[2]", addr(bytes), #bytes)
			local stream = openMemory(3, 1, mem)
			if stream == nil then return end
			local obj
			if RwStreamFindChunk(stream, tag, nil, nil) ~= 0 then obj = reader(stream) end
			local closed = RwStreamClose(stream, nil) ~= 0 and #bytes == mem[1]
			return obj, closed
		end

		local function loadSource(dff, txd)
			local ok, count = pcall(checkFile, dff, 16)
			local validTxd, ntex = pcall(checkFile, txd, 22)
			if not ok or not validTxd or readPtr(0xB4E688) == 0 or readPtr(0xB4E68C) == 0
				or readPtr(0xB4E690) == 0 or readPtr(0xB4E6A0) ~= 0 then return end
			local dffMemory = ffi.new("uintptr_t[2]", addr(dff), #dff)
			local dict, closed = readChunk(txd, 22, readDict)
			if dict == nil then return end
			local prev, source = getDict()
			collecting = {}
			local good = textures(dict, collect, nil) ~= nil and #collecting == ntex and closed
			if good and setDict(dict) ~= nil and getDict() == dict then
				common()
				source, good = readChunk(dff, 16, RpClumpStreamRead, dffMemory)
				stopCommon()
			end
			setDict(prev)
			-- Отлетевшая дверь держит геометрию и текстуры после удаления машины.
			-- Отвязываем их от временного словаря до освобождения его списка.
			collecting = {}
			if textures(dict, collect, nil) == nil then good = false end
			for _, tex in ipairs(collecting) do
				-- Только собственный словарь. Сохраняем винил из TXD, но не даём
				-- SetEditableMaterials заменить его покрасочной работой базовой машины.
				if memory.getuint8(tex+0x10) == 35 then memory.setuint8(tex+0x10, 114) end
				if unlinkTexture(ptr(tex)) == nil or dropTexture(ptr(tex)) == 0 then good = false end
			end
			if getDict() ~= prev or dropDict(dict) == 0 then good = false end
			if source == nil then return end
			if not good or #atomics(addr(source)) ~= count then dropClump(source); return end
			return source
		end
		jit.off(loadSource, true)

		local updateFrame = ffi.cast("void*(__cdecl*)(void*)", 0x7F0910) -- RwFrameUpdateObjects
		local updateMatrix = ffi.cast("void*(__cdecl*)(void*)", 0x7F18A0)
		local transformGeo = ffi.cast("void*(__cdecl*)(void*, const void*)", 0x74BFE0)
		local function modelling(f) return ffi.cast("float*", f + 0x10) end

		local function frameName(frame)
			if frame == 0 then return "" end
			local p = node(ptr(frame))
			if p == nil then return "" end
			return ffi.string(p, 24):match("^[^%z]*"):lower()
		end

		-- RwMatrix: по три координаты в строке, четвёртое слово занято флагами/выравниванием.
		local function matrix(m)
			local a = ffi.new("float[16]")
			if m then ffi.copy(a, m, 64) else a[0], a[5], a[10] = 1, 1, 1 end
			a[3] = 0
			return a
		end

		local function mul(a, b)
			local m = matrix()
			for i = 0, 12, 4 do
				for j = 0, 2 do
					m[i+j] = a[i]*b[j] + a[i+1]*b[4+j] + a[i+2]*b[8+j] + (i == 12 and b[12+j] or 0)
				end
			end
			return m
		end

		local function determinant(m)
			for i = 0, 14 do
				if i % 4 ~= 3 and not (math.abs(m[i]) <= 100) then return 0 end
			end
			return m[0]*(m[5]*m[10]-m[6]*m[9]) + m[1]*(m[6]*m[8]-m[4]*m[10]) + m[2]*(m[4]*m[9]-m[5]*m[8])
		end

		local function relative(world, parent)
			local det = determinant(parent)
			if math.abs(det) <= 1e-6 then return end
			local inv = matrix()
			for i = 0, 2 do
				local a, b = (i+1)%3*4, (i+2)%3*4
				for j = 0, 2 do
					local x, y = (j+1)%3, (j+2)%3
					inv[j*4+i] = (parent[a+x]*parent[b+y] - parent[a+y]*parent[b+x]) / det
				end
			end
			for j = 0, 2 do
				inv[12+j] = -parent[12]*inv[j] - parent[13]*inv[4+j] - parent[14]*inv[8+j]
			end
			local m = mul(world, inv)
			if math.abs(determinant(m)) > 1e-6 then return m end
		end

		local function same(a, b)
			for i = 0, 14 do
				if i % 4 ~= 3 and math.abs(a[i] - b[i]) >= 1e-4 then return false end
			end
			return true
		end

		-- Обход ниже корня: его матрица задаёт положение машины в игровом мире.
		local function walk(root, visit)
			local child = readPtr(root + 0x98)
			while child ~= 0 do
				visit(child, root)
				walk(child, visit)
				child = readPtr(child + 0x9C)
			end
		end

		local function setFrame(f, state, m)
			local dst = modelling(f)
			if state.animated then
				dst[12], dst[13] = m[12], m[13]
				if not state.wheel then dst[14] = m[14] end
			else
				ffi.copy(dst, m, 64)
			end
			return updateMatrix(dst) ~= nil and updateFrame(ptr(f)) ~= nil
		end

		local function place(s, layout, live, src, geo)
			local root, path = s.root, {}
			while live ~= root do
				if live == 0 or #path >= 64 then return false end
				path[#path+1] = live
				live = readPtr(live + 4)
			end
			local target, parent = layout.world[src], matrix()
			local onWheel = false
			if not target then return false end
			for i = #path, 1, -1 do
				local f = path[i]
				local name = frameName(f)
				local dummy = name:match("_dummy$")
				local wheel = not onWheel and name:match("^wheel_")
				-- Кузов бывает родителем детали и может встретиться после неё в списке атомиков.
				if not onWheel and name:match("^ug_") then return false end
				local match = (dummy or name == "chassis" or name == "boat_hi") and layout.nodes[name]
				if wheel then
					onWheel = true
					local axis = name:gsub("_dummy$", "")
					match = layout.nodes[axis .. "_dummy"] or layout.nodes[axis]
					-- Общая сетка колеса, но своя точка крепления у каждой оси.
					if not match then return false end
					target = layout.world[match]
					if frameName(readPtr(src + 4)):match("^wheel_") then target = mul(modelling(src), target) end
				end
				if i == 1 and (not match or not dummy and not wheel) then match = src end
				if match then
					local saved = s.frames[f]
					if not saved then
						-- Поворот анимируемых узлов пишет сама GTA: от матрицы покоя берём только положение.
						local world = onWheel and not wheel and i == 1 and parent or layout.world[match]
						local m = relative(world, parent)
						if not m then return false end
						local hinge = name:match("^door_") or name:match("^bump_") or name:match("^wing_")
							or name == "bonnet_dummy" or name == "boot_dummy" or name == "windscreen_dummy"
						local animated = wheel or (dummy and hinge)
							or name:match("^moving") or name:match("^rotor") or name:match("^prop")
						local rest = animated and matrix() or m
						rest[12], rest[13], rest[14] = m[12], m[13], m[14]
						saved = { name = name, parent = readPtr(f + 4), original = matrix(modelling(f)), rest = rest, animated = animated, wheel = wheel }
						s.frames[f] = saved
						if not setFrame(f, saved, rest) then return false end
					end
					-- Угол двери и высота подвески не входят в матрицу покоя.
					parent = mul(saved.rest, parent)
				else
					parent = mul(modelling(f), parent)
				end
			end
			-- После CollapseFramesCB обе сетки (_ok/_dam) могут висеть на одном dummy.
			-- Преобразуем только геометрию отдельного пакета и только один раз.
			local delta = relative(target, parent)
			if not delta then return false end
			if layout.baked[geo] then return same(layout.baked[geo], delta) end
			layout.baked[geo] = delta
			return same(delta, matrix()) or transformGeo(ptr(geo), delta) ~= nil
		end

		local function part(n)
			local f = readPtr(n + 4)
			local name = frameName(f)
			local hub = f ~= 0 and frameName(readPtr(f + 4)) or ""
			if hub:match("^wheel_") then name = hub end
			if name == "wheel" or name:match("^wheel_") then
				local axis = name:match("^(wheel_[lr][fmb])_dummy$") or name:match("^wheel_[lr][fmb]$")
				if axis then return axis end
			end
			if name:match("^wheel_front") then return "wheel_front" end
			if name:match("^wheel_rear") then return "wheel_rear" end
			if name == "wheel" or name:match("^wheel_") then return "wheel" end
			if name == "chassis_dummy" then return "chassis" end
			if name:match("_dummy$") then
				local suffix = bit.band(flags(ptr(n)), 2) ~= 0 and "_dam" or "_ok"
				return (name:gsub("_dummy$", suffix))
			end
			return name
		end

		local function untint(id)
			local ok, car = sampGetCarHandleBySampVehicleId(id)
			local state = ok and tinted[car]
			if state and mad and doesVehicleExist(car) and getCarPointer(car) == state.ptr then
				pcall(resetTint, car, state.mats)
				tinted[car] = nil
			end
		end

		local function modelClump(base)
			local info = readPtr(MODEL_INFO_PTRS + base*4)
			if info == 0 or not isMemoryOk(info, 32) then return 0 end
			return readPtr(info + 0x1C)
		end

		local function intact(car)
			return isMemoryOk(car, 0x5A0, true) and memory.getfloat(car + 0x4C0, false) > 0
				and bit.rshift(memory.getuint8(car + 0x36, false), 3) ~= 5 -- STATUS_WRECKED
		end

		local function room(bytes)
			local used, limit = readPtr(0x8E4CB4), readPtr(0x8A5A80)
			for _, s in pairs(applied) do bytes = bytes + s.bytes end
			return bytes <= 48*1024*1024 and limit >= used + 8*1024*1024
		end

		-- Считаем записи gRestoreEntries для всего экземпляра, включая детали GTA,
		-- копии колёс и обе стадии повреждения. Оставляем запас до 256.
		local function cost(geo, custom, plates)
			if geo == 0 or readPtr(geo+0x18) ~= 1 or readPtr(geo+0x5C) == 0 then return 256 end
			local mats, count = readPtr(geo + 0x20), readPtr(geo + 0x24)
			if mats == 0 or count == 0 or count > 64 then return 256 end
			local total = 0
			for i = 0, count-1 do
				local mat = readPtr(mats + i*4)
				-- specular у материалов кузова занят флагами блеска CustomCarEnvMap: это норма.
				if mat == 0 then return 256 end
				local name = Skins.textureName(mat)
				local rgba = readPtr(mat+4)
				local rgb = bit.band(rgba, 0xFFFFFF)
				if rgba < 0xFF000000 then total = total + 1 end
				if name == "vehiclelights128" or readPtr(mat) == readPtr(0xB4E68C) then total = total + 3
				elseif rgb == 0x00FF3C or rgb == 0xAF00FF or rgb == 0xFFFF00 or rgb == 0xFF00FF then total = total + 1 end
				if name:match("^#") or name:match("^remap") then total = total + 1 end
				if custom and name == "careplate" then return 256 end
				if custom and name == "carplate" then plates[#plates+1] = mat end
			end
			return total
		end

		-- RpMaterial хранит байты RGBA. Только маркеры, без изменения альфы,
		-- стёкол, обивки и vehiclelights128 (их переключает сама GTA).
		local channels = { [0x00FF3C] = 0, [0xAF00FF] = 1, [0xFFFF00] = 2, [0xFF00FF] = 3 }
		local function repaint(s)
			local colors = readPtr(s.car + 0x434)
			if colors == s.colors then return end
			for mat, marker in pairs(s.paint) do
				local index = bit.band(bit.rshift(colors, channels[marker]*8), 255)
				-- В GTA 128 цветов. Расширенные индексы обрабатывает сам SA-MP
				-- через SetEditableMaterials, не читаем за границей carcols.
				local rgb = index < 128 and bit.band(readPtr(0xB4E480 + index*4), 0xFFFFFF) or marker
				memory.setuint32(mat + 4, math.floor(readPtr(mat + 4)/0x1000000)*0x1000000 + rgb)
			end
			s.colors = colors
		end

		local callbacks = ffi.cast("void(__thiscall*)(void*)", 0x4C7B10)
		local pipelines = ffi.cast("void(__thiscall*)(void*)", 0x4C8900)
		local function prepare(s)
			local info = readPtr(MODEL_INFO_PTRS + s.base*4)
			if not isMemoryOk(info, 0x308) then return false end
			-- Частная копия CVehicleModelInfo. COL и handling заимствованы, в пул
			-- GTA не записываем. SetClump целиком менял бы также extras и тюнинг.
			s.info = ffi.new("uint32_t[?]", 0x308/4)
			ffi.copy(s.info, ptr(info), 0x308)
			s.info[7] = addr(s.source)
			for _, n in ipairs(atomics(addr(s.source))) do
				local g = geometry(n)
				if cost(g, true, {}) > 192 or readPtr(n+4) == 0 then return false end
				local fmt = bit.bor(readPtr(g+8), 0x60) -- LIGHT | MODULATEMATERIALCOLOR
				-- Белый prelight на всём кузове добавляет свет поверх краски.
				-- Сохраняем реальные градиенты и вершинную прозрачность.
				local prelit = readPtr(g+0x30)
				if bit.band(fmt, 8) ~= 0 and prelit ~= 0 then
					local values, white = ffi.cast("const uint32_t*", prelit), true
					for i = 0, readPtr(g+0x14)-1 do
						if values[i] ~= 0xFFFFFFFF then white = false; break end
					end
					if white then fmt = bit.band(fmt, bit.bnot(8)) end
				end
				memory.setuint32(g+8, fmt)
				local mats = readPtr(g+0x20)
				for i = 0, readPtr(g+0x24)-1 do
					local mat = readPtr(mats+i*4)
					local rgb = bit.band(readPtr(mat+4), 0xFFFFFF)
					if channels[rgb] and readPtr(mat) ~= readPtr(0xB4E68C) and Skins.textureName(mat) ~= "vehiclelights128" then
						s.paint[mat] = rgb
					end
				end
			end
			callbacks(s.info)
			pipelines(s.info)
			repaint(s)
			return true
		end

		local function hide(n)
			local f = memory.getuint8(n+2)
			if bit.band(f, 4) ~= 0 then memory.setuint8(n+2, f-4) end
		end

		local function unchanged(s)
			local list = atomics(s.clump)
			if #list ~= s.count then return false end
			for _, n in ipairs(list) do
				local old = s.live[n]
				if not old or old.geo ~= geometry(n) or old.frame ~= readPtr(n+4)
					or bit.band(flags(ptr(n)), 0x803) ~= old.flags then return false end
				if old.hidden then hide(n) end
			end
			return true
		end

		local releaseFull
		local function release(id)
			local s = applied[id]
			if not s then return end
			applied[id], loaded = nil, loaded - 1
			if s.full then releaseFull(id, s); return end
			local car, base, handle = getVehicle(id)
			if car ~= 0 and car == s.car and base == s.base and handle == s.handle
				and readPtr(car + 0x18) == s.clump and readPtr(s.clump + 4) == s.root then
				local live, owned = atomics(s.clump), false
				-- Адрес в пуле может повториться. Частная сетка остаётся живой
				-- благодаря source, даже если GTA уже уничтожила исходный atomic.
				for _, n in ipairs(live) do
					local livePart = s.live[n]
					if livePart and livePart.hidden and livePart.visible and livePart.geo == geometry(n)
						and livePart.frame == readPtr(n+4) and livePart.flags == bit.band(flags(ptr(n)), 0x803) then
						memory.setuint8(n+2, bit.bor(memory.getuint8(n+2), 4))
					end
					local old = s.saved[n]
					if old and geometry(n) == old.geo and readPtr(n+4) == old.frame then
						if not owned then untint(id); owned = true end
						memory.setuint32(n+0x48, old.render)
						local original = geometry(addr(old.copy))
						if setGeo(ptr(n), ptr(original), 0) == nil or geometry(n) ~= original then supported = false end
					end
				end
				if owned or s.installing then
					walk(s.root, function(f, parent)
						local saved = s.frames[f]
						if saved and saved.parent == parent and saved.name == frameName(f)
							and not setFrame(f, saved, saved.original) then supported = false end
					end)
				end
			end
			for _, old in pairs(s.saved) do
				Skins.clearVehicleGlass(old.geo)
				if destroy(old.copy) == 0 then supported = false end
			end
			if dropClump(s.source) == 0 then supported = false end
		end

		local function plate(s)
			if #s.plates == 0 then return true end
			local tex = readPtr(s.car + 0x588)
			if tex == 0 or tex == s.plate then return true end
			if not isMemoryOk(tex, 88, true) or readPtr(tex) == 0 then return false end
			for _, material in ipairs(s.plates) do
				if setTexture(ptr(material), ptr(tex)) == nil or readPtr(material) ~= tex then return false end
			end
			s.plate = tex
			return true
		end

		-- Полная замена для легковых (тип 0): модель проходит шаги штатной
		-- CVehicleModelInfo::SetClump (иерархия, стёкла, фары, детали повреждений) на
		-- собственной копии CVehicleModelInfo, машине выдаётся экземпляр CreateInstance.
		-- Цвета красит сама GTA по маркерам при каждой отрисовке.
		-- Саму SetClump (0x4C95C0) не зовём: на неё вешаются плагины (VehFuncs и др.),
		-- которые запоминают данные модели по номеру. Вызов на общей модели базы
		-- подменял им данные 602, и следующая созданная Alpha падала в RpAtomicClone.
		local allocStruct = ffi.cast("void*(__thiscall*)(void*)", 0x4C94C0)
		local constructStruct = ffi.cast("void*(__thiscall*)(void*)", 0x4C8D60)
		local clumpSetClump = ffi.cast("void(__thiscall*)(void*, void*)", 0x4C4F70)
		local renderCallbacks = ffi.cast("void(__thiscall*)(void*)", 0x4C7B10)
		local setFrameIds = ffi.cast("void(__thiscall*)(void*, uint32_t)", 0x4C5460)
		local renderPipelines = ffi.cast("void(__thiscall*)(void*)", 0x4C8900)
		local preprocess = ffi.cast("void(__thiscall*)(void*)", 0x4C8E60)
		local reduceMaterials = ffi.cast("void(__thiscall*)(void*)", 0x4C8BD0)
		local customPlate = ffi.cast("void(__thiscall*)(void*)", 0x4C9450)
		local function setClump(info, source)
			local p = ffi.cast("uint32_t*", info)
			local vs = allocStruct(ptr(readPtr(0xB4E680)))
			if vs == nil then return false end
			p[0x5C/4] = addr(constructStruct(vs))
			clumpSetClump(info, source)
			renderCallbacks(info)
			setFrameIds(info, readPtr(0x8A7740 + p[0x3C/4]*4))
			renderPipelines(info)
			preprocess(info)
			reduceMaterials(info)
			local b = ffi.cast("uint8_t*", info)
			b[0x2D2], b[0x2D3], b[0x2D4], b[0x2D5] = 255, 255, 255, 255
			customPlate(info)
			return true
		end
		local createInstance = ffi.cast("void*(__thiscall*)(void*)", 0x4C9680)
		local deleteRwObject = ffi.cast("void(__thiscall*)(void*)", 0x4C9890)
		local txdAddRef = ffi.cast("void(__cdecl*)(int)", 0x731A00)
		-- Копия делит с базой коллизию и словарь: DeleteRwObject удалил бы коллизию базы
		-- (флаг «загружена с моделью») и снял чужую ссылку на словарь.
		local function deleteInfo(info)
			local p = ffi.cast("uint8_t*", info)
			ffi.cast("uint32_t*", p + 0x14)[0] = 0
			p[0x13] = bit.band(p[0x13], 0xF7)
			txdAddRef(ffi.cast("int16_t*", p + 0xA)[0])
			deleteRwObject(info)
		end
		local frameCreate = ffi.cast("void*(__cdecl*)()", 0x7F0410)
		local frameAddChild = ffi.cast("void*(__cdecl*)(void*, void*)", 0x7F0B00)
		local CAR_NODES, NODE_COUNT = 0x648, 25

		-- CVehicleStructure берётся из пула (0xB4E680); пустой пул - нулевой указатель.
		local function structSlots()
			local pool = readPtr(0xB4E680)
			if pool == 0 then return 0 end
			local map, size, free = readPtr(pool + 4), readPtr(pool + 8), 0
			if map == 0 or size <= 0 or size > 4096 then return 0 end
			for i = 0, size - 1 do
				if bit.band(memory.getuint8(map + i), 0x80) ~= 0 then free = free + 1 end
			end
			return free
		end

		local function frames(clump)
			local found, root = {}, readPtr(clump + 4)
			found[frameName(root)] = found[frameName(root)] or root
			walk(root, function(f) local n = frameName(f); if n ~= "" and not found[n] then found[n] = f end end)
			return found, root
		end

		-- Фары, стоп-сигналы и выхлоп GTA берёт из CVehicleStructure модели базы
		-- (CAutomobile::PreRender). На время PreRender нашей машины подставляем в модель
		-- базы свою структуру. Переходник стоит в слоте PreRender таблицы CAutomobile и
		-- ищет машину в своей таблице: {машина, адрес поля m_pVehicleStruct, структура}.
		local AUTO_VTABLE, PRERENDER = 0x871120, 17
		local THUNK_SIG, SLOTS = 0x46525053, 16
		local preTable
		local function le(n) return bit.band(n, 255), bit.band(bit.rshift(n, 8), 255), bit.band(bit.rshift(n, 16), 255), bit.rshift(n, 24) % 256 end
		local function preRenderTable()
			if preTable then return preTable end
			local slot = AUTO_VTABLE + PRERENDER*4
			local current = readPtr(slot)
			-- Скрипт перезапускали: переходник уже стоит, берём его таблицу.
			if isMemoryOk(current - 8, 8) and readPtr(current - 8) == THUNK_SIG then
				preTable = ffi.cast("uint32_t*", readPtr(current - 4))
				for i = 0, SLOTS*3 - 1 do preTable[i] = 0 end
				return preTable
			end
			local mem = ffi.C.VirtualAlloc(nil, 4096, 0x3000, 0x40)
			if mem == nil then return nil end
			local base = addr(mem)
			local tbl, code = base + 0x100, base + 8
			ffi.fill(ptr(tbl), SLOTS*12)
			local o1, o2, o3, o4 = le(current)
			local t1, t2, t3, t4 = le(tbl)
			local bytes = {
				0x56, 0x57, 0xBE, t1, t2, t3, t4, 0xBF, SLOTS, 0, 0, 0,  -- push esi; push edi; mov esi, tbl; mov edi, SLOTS
				0x39, 0x0E, 0x74, 0x0F, 0x83, 0xC6, 0x0C, 0x4F, 0x75, 0xF6, -- cmp [esi], ecx; je found; add esi, 12; dec edi; jnz
				0x5F, 0x5E, 0xB8, o1, o2, o3, o4, 0xFF, 0xE0,            -- pop edi; pop esi; jmp original
				0x8B, 0x7E, 0x04, 0xFF, 0x37, 0x8B, 0x46, 0x08, 0x89, 0x07, -- found: edi = slot; push [edi]; [edi] = struct
				0x57, 0xB8, o1, o2, o3, o4, 0xFF, 0xD0,                    -- push edi; call original (ecx = машина)
				0x5F, 0x8F, 0x07, 0x5F, 0x5E, 0xC3,                        -- pop edi; pop [edi]; pop edi; pop esi; ret
			}
			for i, b in ipairs(bytes) do memory.setuint8(code + i - 1, b) end
			memory.setuint32(base, THUNK_SIG)
			memory.setuint32(base + 4, tbl)
			memory.setuint32(slot, code, true)
			preTable = ffi.cast("uint32_t*", tbl)
			return preTable
		end

		local function preRenderSet(car, slotAddr, struct)
			local t = preRenderTable()
			if not t then return end
			for i = 0, SLOTS - 1 do
				if t[i*3] == car or (struct ~= 0 and t[i*3] == 0) then
					t[i*3+1], t[i*3+2] = slotAddr, struct
					t[i*3] = struct ~= 0 and car or 0
					return
				end
			end
		end

		-- Открывающиеся фары в формате VehFuncs: узел f_popl=ax45s6 (ось, градусы, скорость).
		-- Без VehFuncs они у других игроков не двигались бы - анимируем сами, как ZR-350:
		-- открыты, пока заведён двигатель и горят фары.
		local function findPops(inst)
			local pops = {}
			walk(readPtr(inst + 4), function(f)
				local name = frameName(f)
				if name:match("^f_pop") then
					local axis, deg = name:match("a([xyz])(%-?[%d%.]+)")
					local speed = tonumber(name:match("s([%d%.]+)")) or 6
					if axis and tonumber(deg) then
						local orig = ffi.new("float[16]")
						ffi.copy(orig, ptr(f + 0x10), 64)
						pops[#pops+1] = { frame = f, orig = orig, axis = axis, max = math.rad(tonumber(deg)), speed = math.rad(speed), angle = 0 }
					end
				end
			end)
			return pops
		end

		local function animatePops(s)
			if not s.pops or #s.pops == 0 then return end
			local car = s.car
			local flags = memory.getuint8(car + 0x428)
			local override = memory.getuint8(car + 0x4A8)
			local siren = memory.getuint16(car + 0x45C)
			local on = bit.band(memory.getuint8(car + 0x36), 0xF8) ~= 0x28 and bit.band(flags, 0x10) ~= 0
				and (override == 2 or override ~= 1 and bit.band(flags, 0x40) ~= 0 or siren ~= 0 and siren ~= 0xFFFF)
			local step = memory.getfloat(0xB7CB5C)
			for _, p in ipairs(s.pops) do
				local target = on and p.max or 0
				local d = target - p.angle
				if d ~= 0 then
					local delta = p.speed * step * (d > 0 and 1 or -1)
					p.angle = (math.abs(delta) >= math.abs(d)) and target or p.angle + delta
					local o, m = p.orig, ffi.cast("float*", p.frame + 0x10)
					local c, sn = math.cos(p.angle), math.sin(p.angle)
					ffi.copy(m, o, 64)
					if p.axis == "x" then
						for i = 0, 2 do m[4+i], m[8+i] = o[4+i]*c + o[8+i]*sn, o[8+i]*c - o[4+i]*sn end
					elseif p.axis == "y" then
						for i = 0, 2 do m[i], m[8+i] = o[i]*c - o[8+i]*sn, o[i]*sn + o[8+i]*c end
					else
						for i = 0, 2 do m[i], m[4+i] = o[i]*c + o[4+i]*sn, o[4+i]*c - o[i]*sn end
					end
					updateFrame(ptr(p.frame))
				end
			end
		end

		function releaseFull(id, s)
			preRenderSet(s.car, 0, 0)
			local car, base, handle = getVehicle(id)
			if s.inst ~= 0 and car ~= 0 and car == s.car and base == s.base and handle == s.handle
				and readPtr(car + 0x18) == s.inst then
				untint(id)
				memory.copy(readPtr(s.old + 4) + 0x10, readPtr(s.inst + 4) + 0x10, 0x40, true)
				memory.setuint32(car + 0x18, s.old)
				for i = 0, NODE_COUNT - 1 do memory.setuint32(car + CAR_NODES + i*4, s.nodes[i]) end
				updateFrame(ptr(readPtr(s.old + 4)))
				for _, n in ipairs(atomics(s.inst)) do Skins.clearVehicleGlass(geometry(n)) end
				if dropClump(ptr(s.inst)) == 0 then supported = false end
			elseif s.inst ~= 0 and (car == 0 or readPtr(car + 0x18) ~= s.inst) then
				-- Экземпляр удалила сама GTA вместе с машиной; прежний клон теперь наш.
				if s.old ~= 0 and dropClump(ptr(s.old)) == 0 then supported = false end
			end
			if s.info then deleteInfo(s.info) end
		end

		local function applyFull(id, e, car, clump, handle, source)
			local info = readPtr(MODEL_INFO_PTRS + e.base*4)
			if not isMemoryOk(info, 0x308) or readPtr(info + 0x3C) ~= 0 or readPtr(info + 0x5C) == 0
				or structSlots() < 4 then dropClump(source); return false end
			local total, plates = 0, {}
			for _, n in ipairs(atomics(addr(source))) do
				total = total + cost(geometry(n), true, plates)
				if total > 192 then dropClump(source); return false end
			end
			-- Копия модели базы: handling, тип, колёса. Структура и клон - свои.
			local private = ffi.new("uint8_t[?]", 0x308)
			ffi.copy(private, ptr(info), 0x308)
			local pinfo = ffi.cast("uint32_t*", private)
			pinfo[0x5C/4] = 0
			local ok, done = pcall(setClump, private, source)
			ok = ok and done
			local s = { full = true, car = car, base = e.base, handle = handle, model = modelClump(e.base), old = clump,
				inst = 0, bytes = 2*e.pc.dff.s + e.pc.txd.s, key = key(e.id, e.rev), plates = {}, nodes = {} }
			if not ok or pinfo[7] ~= addr(source) or pinfo[0x5C/4] == 0 then
				-- Не дошли до конца. Пока m_pRwObject не наш, DeleteRwObject уничтожил бы
				-- клон модели базы - в этом случае теряем только структуру из пула.
				if pinfo[7] == addr(source) and pinfo[0x5C/4] ~= 0 then deleteInfo(private) else dropClump(source) end
				return false
			end
			s.info = private
			applied[id], loaded = s, loaded + 1
			local inst = addr(createInstance(private))
			if inst == 0 then release(id); return false end
			-- Номер машины: материалы carplate этого экземпляра.
			for _, n in ipairs(atomics(inst)) do cost(geometry(n), true, s.plates) end
			local named, root = frames(inst)
			local oldRoot = readPtr(clump + 4)
			memory.copy(root + 0x10, oldRoot + 0x10, 0x40, true)
			for i = 0, NODE_COUNT - 1 do
				local f = readPtr(car + CAR_NODES + i*4)
				s.nodes[i] = f
			end
			local nodes = {}
			for i = 0, NODE_COUNT - 1 do
				local f = s.nodes[i]
				if f ~= 0 then
					local target = named[frameName(f)]
					if not target then
						-- Узла нет в загруженной модели: пустой узел на месте штатного,
						-- чтобы двери, повреждения и колёса GTA не получили нулевой кадр.
						target = addr(frameCreate())
						if target == 0 then dropClump(ptr(inst)); release(id); return false end
						memory.copy(target + 0x10, f + 0x10, 0x40, true)
						local parent = named[frameName(readPtr(f + 4))] or root
						if frameAddChild(ptr(parent), ptr(target)) == nil then dropClump(ptr(inst)); release(id); return false end
					end
					nodes[i] = target
				else
					nodes[i] = 0
				end
			end
			untint(id)
			for i = 0, NODE_COUNT - 1 do memory.setuint32(car + CAR_NODES + i*4, nodes[i]) end
			memory.setuint32(car + 0x18, inst)
			s.inst, s.clump, s.root = inst, inst, root
			updateFrame(ptr(root))
			if not plate(s) then release(id); return false end
			s.pops = findPops(inst)
			preRenderSet(car, info + 0x5C, pinfo[0x5C/4])
			return true
		end

		local function apply(id, e, car, clump, handle, dff, txd)
			local root, model = readPtr(clump + 4), modelClump(e.base)
			if root == 0 or model == 0 or model == clump or not isMemoryOk(model, 12)
				or memory.getuint8(model, false) ~= 2 or readPtr(model+4) == root then return false end
			local source = loadSource(dff, txd)
			if source == nil then return false end
			if readPtr(readPtr(MODEL_INFO_PTRS + e.base*4) + 0x3C) == 0 then
				local current, base, currentHandle = getVehicle(id)
				if current ~= car or base ~= e.base or currentHandle ~= handle or readPtr(car+0x18) ~= clump or not intact(car) then
					dropClump(source); return false
				end
				return applyFull(id, e, car, clump, handle, source)
			end
			local current, base, currentHandle = getVehicle(id)
			if current ~= car or base ~= e.base or currentHandle ~= handle or readPtr(car+0x18) ~= clump
				or readPtr(clump+4) ~= root or modelClump(base) ~= model or not intact(car) then
				dropClump(source)
				return false
			end
			local parts, plates = {}, {}
			local layout = { nodes = {}, world = {}, baked = {} }
			local sourceRoot = readPtr(addr(source) + 4)
			if sourceRoot == 0 then dropClump(source); return false end
			walk(sourceRoot, function(f, parent)
				layout.nodes[frameName(f)] = f
				layout.world[f] = mul(modelling(f), layout.world[parent] or matrix())
			end)
			for _, n in ipairs(atomics(addr(source))) do
				local name = part(n)
				if name ~= "" and geometry(n) ~= 0 then
					parts[name] = n
					if name:match("^wheel_[lr][fmb]$") then parts.wheel = parts.wheel_rf or parts.wheel or n end
				end
			end
			local live = atomics(clump)
			local state = { car = car, base = e.base, handle = handle, model = model, clump = clump, root = root, source = source,
				bytes = 2*e.pc.dff.s + e.pc.txd.s, saved = {}, frames = {}, live = {}, count = #live, installing = true, plates = plates, paint = {}, key = key(e.id, e.rev) }
			local body, budget = false, 0
			applied[id], loaded = state, loaded + 1
			if not prepare(state) then release(id); return false end
			untint(id)
			for _, n in ipairs(live) do
				local frame, mask = readPtr(n+4), bit.band(flags(ptr(n)), 0x803)
				if frame == 0 or geometry(n) == 0 then release(id); return false end
				local name = part(n)
				local src = parts[name]
				if not src and name:match("^wheel_[lr][fmb]$") then src = parts.wheel end
				if not src and name:match("_dam$") then src = parts[(name:gsub("_dam$", "_ok"))] end
				if not src and (name == "wheel_front" or name == "wheel_rear") then
					src = parts.wheel_front or parts.wheel_rear
				end
				if name:match("^ug_") or mask >= 0x800 and not name:match("^wheel_") and not name:match("^bump_") then src = nil end
				local geo = geometry(src or n)
				local livePart = { frame = frame, flags = mask, geo = geo }
				state.live[n] = livePart
				if not src then
					livePart.hidden, livePart.visible = true, bit.band(memory.getuint8(n+2), 4) ~= 0
					hide(n)
				else
					budget = budget + cost(geo, true, plates)
					if budget > 192 then release(id); return false end
					local copy = clone(ptr(n))
					if copy == nil then release(id); return false end
					state.saved[n] = { copy = copy, geo = geo, frame = frame, render = readPtr(n+0x48) }
					if geometry(addr(copy)) ~= geometry(n) or not place(state, layout, frame, readPtr(src + 4), geo)
						or setGeo(ptr(n), ptr(geo), 0) == nil or geometry(n) ~= geo then release(id); return false end
					local render = readPtr(src+0x48)
					if render ~= 0 and not name:match("^wheel") then memory.setuint32(n+0x48, render) end
					if name == "chassis" or name == "boat_hi" then body = true end
				end
			end
			if not body or not plate(state) then release(id); return false end
			state.installing = false
			return true
		end

		local function checkCache(e)
			local d, t = e.pc.dff, e.pc.txd
			d.have = valid(dir .. d.f, d) ~= nil
			t.have = valid(dir .. t.f, t) ~= nil
		end

		local function fetch(file, descriptor, done)
			local now = os.time()
			if pending[file] then return end
			serial = serial + 1
			local request = { untilTime = now + 60, version = version, descriptor = descriptor }
			pending[file] = request
			createDirectory(getWorkingDirectory() .. "\\resource")
			createDirectory(getWorkingDirectory() .. "\\resource\\sfrp")
			createDirectory(dir)
			local tmp = dir .. file .. "." .. now .. "." .. serial .. ".part"
			request.tmp = tmp
			UI.download(url .. file .. "?v=" .. version .. "&t=" .. now, tmp, function(_, status)
				if status ~= dlstatus.STATUS_ENDDOWNLOADDATA then return end
				if pending[file] ~= request or version ~= request.version then os.remove(tmp); return end
				pending[file] = nil
				if descriptor and not valid(tmp, descriptor) then
					os.remove(tmp)
					descriptor.error = now + 15
				elseif done then
					done(tmp)
				else
					os.remove(dir .. file)
					if os.rename(tmp, dir .. file) then
						descriptor.error, descriptor.have = nil, true
					else
						os.remove(tmp)
						descriptor.error = now + 15
					end
				end
			end)
		end

		function V.manifest(v)
			v = v % 4294967296
			if v == version then return end
			version, entries, pending, retry, refresh = v, {}, {}, {}, 0
			V.list, bulk, V.listed, prompted = {}, false, false, false
		end
		function V.assign(bs)
			local id = raknetBitStreamReadInt16(bs)
			local model = raknetBitStreamReadInt32(bs) % 4294967296
			local rev, base = raknetBitStreamReadInt16(bs) % 65536, raknetBitStreamReadInt16(bs)
			if id < 1 or id >= 2000 then return end
			if model == 0 or rev == 0 or base < 400 or base > 611 then V.forget(id); return end
			wanted[id] = { id = model, base = base, rev = rev }
		end
		function V.skipMod(id, event, component)
			if not applied[id] then return false end
			if event == 1 then return true end
			return event == 2 and component >= 1000 and component <= 1193 and component ~= 1008
				and component ~= 1009 and component ~= 1010 and component ~= 1086 and component ~= 1087
		end
		function V.forget(id)
			wanted[id] = nil
			if applied[id] and mainThread == ffi.C.GetCurrentThreadId() then release(id) end
		end
		function V.reset()
			for id in pairs(applied) do V.forget(id) end
			version, entries, wanted, pending, retry, refresh = 0, {}, {}, {}, {}, 0
			V.list, V.listed, V.debug, bulk, prompted, dialogOpen = {}, false, false, false, false, false
		end
		local function readList(tmp)
			local f = io.open(tmp, "rb")
			if not f then return end
			local bytes = f:read(2097153)
			f:close()
			if not bytes or #bytes > 2097152 then os.remove(tmp); return end
			local ok, data = pcall(decodeJson, bytes)
			os.remove(tmp)
			if not ok or type(data) ~= "table" or data.v ~= version or type(data.vehicles) ~= "table" then return end
			for _, e in ipairs(data.vehicles) do
				if type(e) == "table" and type(e.id) == "number" and type(e.rev) == "number" and type(e.pc) == "table" then
					local k = key(e.id, e.rev)
					local d, t = e.pc.dff, e.pc.txd
					if type(d) == "table" and type(t) == "table" and d.f == k .. ".dff" and t.f == k .. ".txd"
						and type(d.s) == "number" and type(t.s) == "number" and d.s > 0 and t.s > 0 and d.s + t.s <= 6291456
						and d.s % 1 == 0 and t.s % 1 == 0 and e.id > 0 and e.id <= 4294967295 and e.id % 1 == 0
						and e.rev >= 1 and e.rev <= 65535 and e.rev % 1 == 0
						and type(e.base) == "number" and e.base >= 400 and e.base <= 611 and e.base % 1 == 0
						and type(d.h) == "string" and #d.h == 32 and d.h:match("^%x+$")
						and type(t.h) == "string" and #t.h == 32 and t.h:match("^%x+$") then
						d.h, t.h = d.h:lower(), t.h:lower()
						d.have, t.have, d.error, t.error = nil, nil, nil, nil
						local label = e.name
						e.label = type(label) == "string" and #label <= 128 and label:gsub("[%c%%]", "") or ""
						entries[e.id] = e
					end
				end
			end
			cleanCache(dir, entries)
			for _, e in pairs(entries) do V.list[#V.list+1] = e end
			table.sort(V.list, function(a, b) return a.id < b.id end)
			refresh, V.listed = math.huge, true
		end
		function V.setMode(mode)
			setConfig("vehicles_mode", mode)
			bulk, prompted = false, false
			if mode == SKINS_OFF then
				pending = {}
				if not V.listed then refresh = 0 end
			end
		end
		function V.downloadAll()
			if cfg.vehicles_mode == SKINS_OFF then V.setMode(SKINS_NEEDED) end
			bulk = true
		end
		function V.clearCache()
			V.setMode(SKINS_OFF)
			cleanCache(dir, {})
			for _, e in ipairs(V.list) do e.pc.dff.have, e.pc.txd.have = false, false end
		end
		function V.stats()
			local have, total, missing = 0, 0, 0
			for _, e in ipairs(V.list) do
				local d, t = e.pc.dff, e.pc.txd
				total = total + d.s + t.s
				if d.have and t.have then have = have + 1 end
				missing = missing + (not d.have and d.s or 0) + (not t.have and t.s or 0)
			end
			return have, total, missing, next(pending) ~= nil, supported, version
		end
		function V.status(e)
			local d, t = e.pc.dff, e.pc.txd
			if pending[d.f] or pending[t.f] then return "загрузка" end
			if d.error or t.error then return "ошибка загрузки" end
			if retry[key(e.id, e.rev)] then return "ошибка модели" end
			if d.have == nil then return "проверка" end
			return d.have and t.have and "скачана" or "не скачана"
		end

		local function downloads()
			local now = os.time()
			for file, r in pairs(pending) do
				if now >= r.untilTime then
					pending[file] = nil
					os.remove(r.tmp)
					if r.descriptor then r.descriptor.error = now + 15 end
				end
			end
			if now >= refresh then
				refresh = now + 15
				fetch("manifest.json", nil, readList)
			end
			if not V.listed then return end
			local mode = cfg.vehicles_mode
			local needed = {}
			for id, a in pairs(wanted) do
				local e = entries[a.id]
				if e and e.rev == a.rev and e.base == a.base then needed[e] = true end
			end
			local missing, checking = 0, false
			for _, e in ipairs(V.list) do
				local d, t = e.pc.dff, e.pc.txd
				if d.have == nil then
					if checking then return end
					checkCache(e)
					checking = true
				end
				if not d.have or not t.have then
					missing = missing + (not d.have and d.s or 0) + (not t.have and t.s or 0)
					if not next(pending) and (bulk or mode == SKINS_ALL or mode == SKINS_NEEDED and needed[e]) then
						local f = not d.have and d or t
						if not f.error or f.error <= now then fetch(f.f, f) end
					end
				end
			end
			if missing == 0 then bulk = false end
			if dialogOpen then
				local result, button = sampHasDialogRespond(dialog)
				if result then
					dialogOpen = false
					if button == 1 then V.setMode(SKINS_ALL) end
				end
			elseif mode == SKINS_ASK and missing > 0 and not prompted and not sampIsDialogActive() and not sampIsChatInputActive() then
				prompted, dialogOpen = true, true
				sampShowDialog(dialog, UI.highlight .. "Транспорт игроков", string.format(UI.normal .. "Скачать недостающие модели транспорта (" .. hl("%.1f МБ") .. ")?", missing/1048576), "Скачать", "Позже", 0)
			end
		end

		function V.process()
			mainThread = ffi.C.GetCurrentThreadId()
			local enabled = supported and cfg.vehicles_mode ~= SKINS_OFF and has(64)
			for id, s in pairs(applied) do
				local car, base, handle = getVehicle(id)
				local a = wanted[id]
				local e = a and entries[a.id]
				if not enabled or not e or e.rev ~= a.rev or e.base ~= base or s.key ~= key(a.id, a.rev)
					or a.base ~= base or car ~= s.car or readPtr(car + 0x18) ~= s.clump
					or handle ~= s.handle or modelClump(base) ~= s.model or readPtr(s.clump + 4) ~= s.root or not intact(car)
					or not (s.full or unchanged(s)) or not plate(s) then
					release(id)
				elseif not s.full then
					repaint(s)
				else
					animatePops(s)
				end
			end
			if not enabled or not supported or version == 0 then return end
			downloads()
			for id, a in pairs(wanted) do
				local e = entries[a.id]
				if not applied[id] and loaded < 12 and e and e.rev == a.rev and e.base == a.base and e.pc.dff.have and e.pc.txd.have then
					local car, base, handle = getVehicle(id)
					if car ~= 0 and base == a.base and intact(car) and room(2*e.pc.dff.s + e.pc.txd.s) then
						local d, t, k = e.pc.dff, e.pc.txd, key(e.id, e.rev)
						local clump = readPtr(car + 0x18)
						if clump ~= 0 and (retry[k] or 0) <= os.time() then
							local dff = valid(dir .. d.f, d)
							local txd = dff and valid(dir .. t.f, t)
							if not dff or not txd then
								d.have, t.have = dff ~= nil, txd ~= nil
							else
								retry[k] = nil
								local ok, installed = pcall(apply, id, e, car, clump, handle, dff, txd)
								if not ok or not installed then
									release(id)
									retry[k] = os.time() + 60
								end
								return
							end
						end
					end
				end
			end
		end
	end
	initVehicles()

	function Skins.forget(playerId)
		assigned[playerId] = nil
	end
end

------------------------------------------------------------------------------------------
-- Загружаемый маппинг (php-api docs/guides/mappings.md): паки DFF/TXD/COL с dl.sf-rp.com/mappings
-- заменяют стандартные модели. Загружает их ModLoader: включённый пак лежит в
-- modloader\sfrp-maps\{пак}_{версия}, выключенный - в moonloader\resource\sfrp\maps (туда же
-- качаются недокачанные файлы, чтобы ModLoader их не увидел). Коллизия - см. maps.installCollision.
-- Поля Skins.maps, а не локальные: у главной функции файла не больше 200 локальных (LuaJIT)
------------------------------------------------------------------------------------------

Skins.maps = {
	FEATURE = 32,
	ID_MANIFEST = 1009,         -- s->c: u32 номер манифеста
	OFF = 0, ON = 1, ASK = 2,   -- cfg.maps_mode
	version = 0,
	list = {},                  -- паки из манифеста
	disabled = {},              -- [номер пака] = true - выключен игроком
	queue = {},                 -- что скачать: { url, tmp, size }
	restart = false             -- набор включённых паков менялся: показать "перезапустите игру"
}

do
	local maps = Skins.maps
	local URL = "https://" .. DOWNLOAD_SITE .. "/mappings/"
	local ON_DIR = Skins.MODLOADER .. "sfrp-maps\\"
	local OFF_DIR = getWorkingDirectory() .. "\\resource\\sfrp\\maps\\"
	local DISABLED_PATH = getWorkingDirectory() .. "\\config\\sfrp-maps.txt"
	local COL_LIST = OFF_DIR .. "collision.txt"     -- что собрано в ON_DIR\collision
	local DIALOG_ID = 32543
	local DOWNLOAD_TIMEOUT = 120.0
	local active                -- { started } - качается файл
	local pending               -- скачанный манифест
	local prompted, dialogOpen = false, false
	local disabledLoaded = false

	local function fileSize(path)
		local f = io.open(path, "rb")
		if not f then
			return -1
		end
		local size = f:seek("end")
		f:close()
		return size
	end

	local function makeDirs(path)
		local at = path:find("\\", 4, true)
		while at do
			local dir = path:sub(1, at - 1)
			if not doesDirectoryExist(dir) then
				createDirectory(dir)
			end
			at = path:find("\\", at + 1, true)
		end
	end

	local function move(from, to)
		makeDirs(to)
		os.remove(to)
		return os.rename(from, to)
	end

	local function names(dir)
		local out = {}
		local handle, name = findFirstFile(dir .. "*")
		while handle and name do
			if name ~= "." and name ~= ".." then
				out[#out + 1] = name
			end
			name = findNextFile(handle)
		end
		if handle then
			findClose(handle)
		end
		return out
	end

	local function key(e)
		return e.id .. "_" .. e.rev
	end

	-- Прежние версии и снятые паки. Чужие папки (не {число}_{число}) не трогаем
	local function clean(root)
		local keep = {}
		for _, e in ipairs(maps.list) do
			keep[key(e)] = true
		end
		for _, dir in ipairs(names(root)) do
			if dir:match("^%d+_%d+$") and not keep[dir] then
				for _, name in ipairs(names(root .. dir .. "\\")) do
					os.remove(root .. dir .. "\\" .. name)
				end
				ffi.C.RemoveDirectoryA(root .. dir)
				if root == ON_DIR then
					maps.restart = true
				end
			end
		end
	end

	local function colPath(e, f)
		return OFF_DIR .. key(e) .. "\\" .. f.f:match("/(.+)$"):lower()
	end

	-- Скачанная коллизия включённых паков: архив района -> модель -> файл (модель в нескольких паках - из
	-- последнего) и то же строкой: "{архив} {пак}_{версия}\{модель}.col"
	local function wantedCollision()
		local archives, lines = {}, {}
		for _, e in ipairs(cfg.maps_mode == maps.ON and maps.list or {}) do
			for _, f in ipairs(maps.disabled[e.id] and {} or e.col) do
				if fileSize(colPath(e, f)) == f.s then
					local archive = f.a:lower()
					archives[archive] = archives[archive] or {}
					archives[archive][f.f:match("/(.+)%.col$"):lower()] = colPath(e, f)
				end
			end
		end
		for archive, models in pairs(archives) do
			for _, path in pairs(models) do
				lines[#lines + 1] = archive .. " " .. path:sub(#OFF_DIR + 1) .. "\n"
			end
		end
		table.sort(lines)
		return archives, table.concat(lines)
	end

	local function readAll(path)
		local f = io.open(path, "rb")
		local data = f and f:read("*a")
		if f then
			f:close()
		end
		return data or ""
	end

	local function u32(s, at)
		local a, b, c, d = s:byte(at, at + 3)
		return a + b * 256 + c * 65536 + d * 16777216
	end

	-- Архив района, в котором коллизия моделей из models (имя -> COL) заменена. Второе - сколько заменено
	local function mergeCollision(archive, models)
		local out, at, count = {}, 1, 0
		while #archive - at >= 31 and archive:find("^COL[L234]", at) do
			local size = u32(archive, at + 4) + 8
			if size < 32 or at + size - 1 > #archive then
				break
			end
			local new = models[archive:sub(at + 8, at + 29):match("^%Z*"):lower()]
			count = count + (new and 1 or 0)
			out[#out + 1] = new or archive:sub(at, at + size - 1)
			at = at + size
		end
		local data = table.concat(out)
		return data .. ("\0"):rep(-#data % 2048), count
	end
	do
		local function col(name, body)
			return "COL3" .. string.char(24 + #body, 0, 0, 0) .. name .. ("\0"):rep(24 - #name) .. body
		end
		local data, count = mergeCollision(col("Road", "1") .. col("WALL", "22") .. ("\0"):rep(50), { wall = col("wall", "333") })
		assert(count == 1 and #data == 2048 and data:gsub("%z+$", "") == col("Road", "1") .. col("wall", "333"))
	end

	-- Файл из models\gta3.img или gta_int.img игрока
	local function readFromImg(name)
		for _, img in ipairs({ "gta3.img", "gta_int.img" }) do
			local f = io.open(Skins.MODLOADER .. "..\\models\\" .. img, "rb")
			local head = f and f:read(8)
			local dir = head and #head == 8 and head:sub(1, 4) == "VER2" and f:read(u32(head, 5) * 32) or ""
			for at = 1, #dir - 31, 32 do
				if dir:sub(at + 8, at + 31):match("^%Z*"):lower() == name then
					local size = dir:byte(at + 4) + dir:byte(at + 5) * 256
					f:seek("set", u32(dir, at) * 2048)
					local data = f:read(size * 2048)
					f:close()
					return data
				end
			end
			if f then
				f:close()
			end
		end
	end

	-- Коллизия включённых паков - в modloader\sfrp-maps\collision. Отдельный .col на модель не годится: игра
	-- не смотрит, чья модель в архиве, и родной архив района перезаписал бы её. Поэтому кладём архивы района
	-- целиком, с заменёнными моделями. Только при выходе из игры: ModLoader обновил бы .col на ходу, а с новыми
	-- границами игра не находит уже расставленные модели в своих секторах и падает
	function maps.installCollision()
		if not maps.known or not Skins.hasModloader() then
			return
		end
		local archives, list = wantedCollision()
		local old = readAll(COL_LIST)
		if list == old then
			return
		end
		for archive in old:gmatch("([%w_%-]+%.col) [^\n]+") do
			os.remove(ON_DIR .. "collision\\" .. archive)
		end
		local done = true
		for archive, models in pairs(archives) do
			for model, path in pairs(models) do
				models[model] = readAll(path)
			end
			local data, count = mergeCollision(readFromImg(archive) or "", models)
			if count > 0 then
				local f = io.open(ON_DIR .. "collision\\" .. archive, "wb")
				done = f and f:write(data) and done
				if f then
					f:close()
				end
			else
				log("maps: no %s in the game archives", archive)
			end
		end
		local f = io.open(COL_LIST, "wb")
		if f then
			-- Не записалось - в следующий раз соберём заново (список архивов нужен, чтобы убрать старые)
			f:write(list, done and "" or "retry\n")
			f:close()
		end
	end

	-- Разложить файлы по папкам: включённые - в modloader, выключенные - из него; чего нет - скачать.
	-- Можно звать сколько угодно раз: занятый файл переложит следующий вызов
	local function sync()
		maps.queue = {}
		maps.failed = false
		if not Skins.hasModloader() then
			return
		end
		-- Паки в манифесте по старшинству: один файл в нескольких включённых - в modloader кладётся только
		-- из последнего (два одноимённых файла ModLoader выбрал бы сам, наугад)
		local claimed = {}
		for i = #maps.list, 1, -1 do
			local e = maps.list[i]
			local enabled = cfg.maps_mode == maps.ON and not maps.disabled[e.id]
			e.have = 0
			for _, f in ipairs(e.pc) do
				local file = f.f:match("/(.+)$"):lower()
				local on = enabled and not claimed[file]
				if enabled then
					claimed[file] = true
				end
				local name = key(e) .. "\\" .. file
				local onPath, offPath = ON_DIR .. name, OFF_DIR .. name
				local inOn, inOff = fileSize(onPath) == f.s, fileSize(offPath) == f.s
				if inOn or inOff then
					e.have = e.have + 1
				end
				if on and not inOn then
					if inOff then
						maps.restart = move(offPath, onPath) and true or maps.restart
					else
						maps.queue[#maps.queue + 1] = { url = URL .. f.f, tmp = offPath .. ".part", size = f.s }
					end
				elseif not on and fileSize(onPath) >= 0 then
					maps.restart = move(onPath, offPath) and true or maps.restart
				end
			end
			for _, f in ipairs(e.col) do
				local path = colPath(e, f)
				if fileSize(path) == f.s then
					e.have = e.have + 1
				elseif enabled then
					maps.queue[#maps.queue + 1] = { url = URL .. f.f, tmp = path .. ".part", size = f.s }
				end
				makeDirs(ON_DIR .. "collision\\") -- при выходе из игры папку уже не создать
			end
		end
		local _, list = wantedCollision()
		maps.restart = maps.restart or list ~= readAll(COL_LIST)
	end

	local function loadDisabled()
		disabledLoaded = true
		local f = io.open(DISABLED_PATH, "r")
		if f then
			for id in f:read("*a"):gmatch("%d+") do
				maps.disabled[tonumber(id)] = true
			end
			f:close()
		end
	end

	function maps.setEnabled(id, on)
		maps.disabled[id] = not on or nil
		local f = io.open(DISABLED_PATH, "w")
		if f then
			for pack in pairs(maps.disabled) do
				f:write(pack, "\n")
			end
			f:close()
		end
		sync()
	end

	-- Удалить скачанные файлы всех паков (и недокачанные). Скачается снова то, что включено
	function maps.wipe()
		for _, root in ipairs({ ON_DIR, OFF_DIR }) do
			for _, dir in ipairs(names(root)) do
				if dir:match("^%d+_%d+$") then
					for _, name in ipairs(names(root .. dir .. "\\")) do
						os.remove(root .. dir .. "\\" .. name)
					end
					ffi.C.RemoveDirectoryA(root .. dir)
				end
			end
		end
		maps.restart = true
		sync()
	end

	function maps.setMode(mode)
		setConfig("maps_mode", mode)
		sync()
	end

	-- Файл манифеста: "{версия}/{имя}.dff|txd". Имя - только такое, какое бывает у моделей GTA
	local function validFile(f)
		return type(f) == "table" and type(f.f) == "string" and type(f.s) == "number"
			and (f.f:match("^%d+/[%w_%-%(%)%+]+%.dff$") or f.f:match("^%d+/[%w_%-%(%)%+]+%.txd$")) ~= nil
	end
	assert(validFile({ f = "12/kb_planter+bush.dff", s = 1 }) and not validFile({ f = "12/../x.dff", s = 1 })
		and not validFile({ f = "12/x.asi", s = 1 }))

	-- Коллизия: ещё и архив района, в котором она лежит в игре
	local function validCol(f)
		return type(f) == "table" and type(f.f) == "string" and type(f.s) == "number" and type(f.a) == "string"
			and f.f:match("^%d+/[%w_%-%(%)%+]+%.col$") ~= nil and f.a:match("^[%w_%-]+%.col$") ~= nil
	end
	assert(validCol({ f = "12/road.col", s = 1, a = "lae2_1.col" }) and not validCol({ f = "12/road.col", s = 1, a = "..\\x.col" }))

	local function readManifest(path)
		local text = readFile(path)
		os.remove(path)
		local ok, data = pcall(decodeJson, text or "")
		if not ok or type(data) ~= "table" or type(data.packs) ~= "table" then
			log("maps: bad manifest")
			return
		end
		maps.list = {}
		for _, e in ipairs(data.packs) do
			local valid = type(e) == "table" and tonumber(e.id) and tonumber(e.rev) and type(e.pc) == "table"
			local bytes = 0
			for _, f in ipairs(valid and e.pc or {}) do
				valid = valid and validFile(f)
				bytes = bytes + (valid and f.s or 0)
			end
			local col = {}
			for _, f in ipairs(valid and type(e.col) == "table" and e.col or {}) do
				if validCol(f) then
					col[#col + 1] = f
					bytes = bytes + f.s
				end
			end
			if valid then
				-- title и owner - UTF-8, как и ждёт ImGui; чисел с дробной частью в ключах не нужно
				maps.list[#maps.list + 1] = { id = math.floor(e.id), rev = math.floor(e.rev), title = tostring(e.title or ""),
					owner = tostring(e.owner or ""), pc = e.pc, col = col, bytes = bytes, have = 0 }
			end
		end
		maps.version = tonumber(data.v) or maps.version
		maps.known = true
		if Skins.hasModloader() then
			clean(ON_DIR)
			clean(OFF_DIR)
		end
		sync()
	end

	function maps.onManifest(bs)
		if raknetBitStreamReadInt32(bs) == maps.version then
			sync()
			return
		end
		local path = os.getenv("TEMP") .. "\\sfrp-maps.json"
		os.remove(path)
		UI.download(URL .. "manifest.json?v=" .. maps.version .. "&t=" .. os.time(), path, function(_, status)
			if status == dlstatus.STATUS_ENDDOWNLOADDATA then
				pending = path
			end
		end)
	end

	local function startDownload(now)
		local job = table.remove(maps.queue, 1)
		local mine = { started = now }
		active = mine
		makeDirs(job.tmp)
		os.remove(job.tmp)
		UI.download(job.url, job.tmp, function(_, status)
			if status ~= dlstatus.STATUSEX_ENDDOWNLOAD or active ~= mine then
				return
			end
			active = nil
			if fileSize(job.tmp) == job.size and move(job.tmp, (job.tmp:gsub("%.part$", ""))) then
				maps.finished = true    -- в modloader переложит sync() в основном потоке
			else
				os.remove(job.tmp)
				log("map %s: download failed", job.url)
				maps.failed = true
				maps.retryAt = os.clock() + 15      -- не скачалось - попробуем ещё раз
			end
		end)
	end

	function maps.downloading()
		return active ~= nil or #maps.queue > 0
	end

	function maps.reset()
		prompted, dialogOpen = false, false
	end

	function maps.process(now)
		if not disabledLoaded then
			loadDisabled()
		end
		if pending then
			local path = pending
			pending = nil
			readManifest(path)
		end
		if not has(maps.FEATURE) or #maps.list == 0 then
			return
		end
		if not Skins.hasModloader() then
			if cfg.maps_mode ~= maps.OFF then
				Skins.notifyModloader()
			end
			return
		end
		if dialogOpen then
			local result, button = sampHasDialogRespond(DIALOG_ID)
			if result then
				dialogOpen = false
				maps.setMode(button == 1 and maps.ON or maps.OFF)
				chat(button == 1 and "Маппинг игроков скачивается. Отдельные паки: " .. hl("/bwp") .. " -> Маппинг игроков."
					or "Маппинг игроков выключен. Включить: " .. hl("/bwp") .. " -> Маппинг игроков.")
			end
		elseif cfg.maps_mode == maps.ASK and not prompted and not sampIsDialogActive() and not sampIsChatInputActive() then
			prompted, dialogOpen = true, true
			local bytes = 0
			for _, e in ipairs(maps.list) do
				bytes = bytes + e.bytes
			end
			sampShowDialog(DIALOG_ID, UI.highlight .. "Маппинг игроков", string.format(UI.normal .. "На сервере есть маппинг игроков: замена моделей и текстур карты.\nПаков: " .. hl("%d") .. ", всего " .. hl("%.1f МБ") .. ". Скачать и показывать?\n\nОтдельные паки включаются и выключаются в " .. hl("/bwp") .. " -> Маппинг игроков.",
				#maps.list, bytes / 1048576), "Скачать", "Нет", 0)
		end

		if active and now - active.started > DOWNLOAD_TIMEOUT then
			active = nil
			maps.failed = true
			maps.retryAt = os.clock() + 15
		end
		if maps.retryAt and os.clock() >= maps.retryAt and not active and #maps.queue == 0 then
			maps.retryAt = nil
			sync()
		end
		if maps.finished and not active then
			maps.finished = false
			sync()
		end
		if not active and #maps.queue > 0 then
			startDownload(now)
		elseif maps.wasDownloading and not active and not maps.failed then
			chat("Маппинг игроков скачан. Он появится после " .. hl("перезапуска игры") .. " (или сразу, если ModLoader обновит его сам).")
		end
		maps.wasDownloading = maps.downloading()
	end
end

------------------------------------------------------------------------------------------
-- Меню /bwp (mimgui; если его нет, скрипт ставит его сам - UI.installMimgui).
-- Строки ImGui - UTF-8, а скрипт в CP1251: перевод через u8().
------------------------------------------------------------------------------------------

-- Вне блока - только то, что нужно остальному скрипту (у Lua не больше 200 локальных на файл)
local SS = {
	paint = {}, -- цвета рамки и подсказок ImDrawList, отдельно от чата
	profile = {
		width = {800, 100, 8192}, height = {700, 100, 8192},
		frame_x = {0, 0, 8192}, frame_y = {0, 0, 8192}, font = {18, 12, 30}, custom_font = {0, 0, 1},
		left = {7, 0, 300}, top = {7, 0, 300}, x = {0, -300, 8192}, y = {0, -300, 8192},
		png = {0, 0, 1}, quality = {90, 1, 100}, lines = {10, 1, 30},
		rp = {1, 0, 1}, fit = {0, 0, 1},
		players = {1, 0, 1}, server = {1, 0, 1}, ooc = {1, 0, 1}, ads = {1, 0, 1},
	},
}
for key, spec in pairs(SS.profile) do
	CONFIG["ss_" .. key] = spec
	for i = 1, 3 do CONFIG["ss" .. i .. "_" .. key] = spec end
end
CONFIG.ss_grid = {0, 0, 1}
CONFIG.ss_auto = {0, 0, 1}
CONFIG.ss_speed = {8, 1, 40}
CONFIG.ss_sensitivity = {12, 1, 60}
CONFIG.ss_step = {10, 1, 50}
-- Клавиши (коды Windows, 0 - не назначена), меняются в FastSS -> "Клавиши"
CONFIG.key_menu = {0x71, 0, 254}
CONFIG.key_frame = {0x78, 0, 254}
CONFIG.key_shot = {0x7A, 0, 254}
CONFIG.key_cam = {0x72, 0, 254}
CONFIG.key_lock = {0x50, 0, 254}
CONFIG.key_format = {0x7B, 0, 254}
CONFIG.fp_view = {1, 0, 1}              -- вид от первого лица в круге камер GTA (V)
CONFIG.fp_forward = {10, -20, 50}       -- см от головы
CONFIG.fp_up = {5, -20, 30}

for key, spec in pairs(CONFIG) do
	if cfg[key] == nil then cfg[key] = spec[1] end
end

local menuOpen, initMenu, toggleMenu

-- FastSS uses the game's own back buffer (including exclusive fullscreen).
-- Resolve MSAA before readback. GDI+ encodes the selected rectangle with
-- the original row stride, so neither a desktop capture nor a rescale is needed.
ffi.cdef[[
	typedef struct { uint32_t flags; float advance,x0,y0,x1,y1,u0,v0,u1,v1; } SSGlyph;
	void* __stdcall CreateCompatibleDC(void*);
	void* __stdcall CreateDIBSection(void*,const void*,unsigned,void*,void*,unsigned);
	void* __stdcall CreateFontA(int,int,int,int,int,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,unsigned,const char*);
	void* __stdcall SelectObject(void*,void*);
	int __stdcall SetBkMode(void*,int);
	unsigned __stdcall SetTextColor(void*,unsigned);
	int __stdcall GetTextExtentPoint32W(void*,const uint16_t*,int,int*);
	int __stdcall TextOutW(void*,int,int,const uint16_t*,int);
	int __stdcall GdiFlush(void);
	int __stdcall DeleteObject(void*);
	int __stdcall DeleteDC(void*);
	typedef struct { unsigned format, type, usage, pool, samples, quality, width, height; } SSDesc;
	typedef struct { int pitch; unsigned char* pixels; } SSRect;
	typedef struct { unsigned int version; void *callback; int thread, codecs; } SSStartup;
	typedef struct { uint32_t a; uint16_t b,c; uint8_t d[8]; } SSGuid;
	typedef struct { SSGuid guid; unsigned count, type; void* value; } SSParam;
	typedef struct { unsigned count; SSParam param; } SSParams;
	int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char*, int, uint16_t*, int);
	typedef struct { unsigned adapter, type; void* window; unsigned flags; } SSCreation;
	typedef struct { unsigned size; int left, top, right, bottom, work[4]; unsigned flags; } SSMonitor;
	int __stdcall BitBlt(void*,int,int,int,int,void*,int,int,unsigned);
	void* __stdcall GetDC(void*);
	int __stdcall ReleaseDC(void*,void*);
	int __stdcall IsIconic(void*);
	int __stdcall GetClientRect(void*,int*);
	int __stdcall ClientToScreen(void*,int*);
	void* __stdcall MonitorFromWindow(void*,unsigned);
	int __stdcall GetMonitorInfoA(void*,SSMonitor*);
	int __stdcall GdiplusStartup(uintptr_t*, const SSStartup*, void*);
	void __stdcall GdiplusShutdown(uintptr_t);
	int __stdcall GdipCreateBitmapFromScan0(int,int,int,int,unsigned char*,void**);
	int __stdcall GdipSaveImageToFile(void*,const uint16_t*,const SSGuid*,const SSParams*);
	int __stdcall GdipDisposeImage(void*);
]]

function SS.encode(rect, w, h, png, quality, path)
	local gd = ffi.load("gdiplus")
	local token, image = ffi.new("uintptr_t[1]"), ffi.new("void*[1]")
	local encoder = ffi.new("SSGuid", {png and 0x557cf406 or 0x557cf401, 0x1a04, 0x11d3,
		{0x9a,0x73,0,0,0xf8,0x1e,0xf3,0x2e}})
	local params = ffi.new("SSParams")
	local q = ffi.new("uint32_t[1]", quality)
	params.count, params.param.count, params.param.type, params.param.value = 1, 1, 4, q
	params.param.guid = ffi.new("SSGuid", {0x1d5be4b5,0xfa4a,0x452d,{0x9c,0xdd,0x5d,0xb3,0x51,0x05,0xe7,0xeb}})
	local wide = ffi.new("uint16_t[?]", #path + 1)
	assert(ffi.C.MultiByteToWideChar(0, 0, path, -1, wide, #path + 1) > 0, "path")
	assert(gd.GdiplusStartup(token, ffi.new("SSStartup", {1}), nil) == 0, "GDI+")
	local ok, err = pcall(function()
		-- PixelFormat32bppRGB ignores the unused alpha channel of the back buffer.
		assert(gd.GdipCreateBitmapFromScan0(w, h, rect.pitch, 0x22009, rect.pixels, image) == 0, "bitmap")
		if png then
			assert(gd.GdipSaveImageToFile(image[0], wide, encoder, nil) == 0, "PNG")
		else
			assert(gd.GdipSaveImageToFile(image[0], wide, encoder, params) == 0, "JPEG")
		end
	end)
	if image[0] ~= nil then gd.GdipDisposeImage(image[0]) end
	gd.GdiplusShutdown(token[0])
	if not ok then error(err) end
end

function SS.bounds(sw, sh)
	local w, h = math.min(sw, cfg.ss_width), math.min(sh, cfg.ss_height)
	return math.min(sw-w, cfg.ss_frame_x), math.min(sh-h, cfg.ss_frame_y), w, h
end

SS.dir = getGameDirectory() .. "\\screenshots"
SS.dirs = {SS.dir}
for _, id in ipairs({5, 0x1C}) do -- Documents, Local AppData
	local ok, path = pcall(getFolderPath, id)
	if ok and path and path ~= "" then SS.dirs[#SS.dirs+1] = path .. "\\Brentwood screenshots" end
end

-- Real path of a saved file, nil if it is missing or empty. Windows redirects
-- writes in Program Files to VirtualStore without telling the game.
function SS.saved(path)
	local file = io.open(path, "rb")
	if not file then return end
	local size = file:seek("end")
	file:close()
	if not size or size == 0 then return end
	local ok, data = pcall(getFolderPath, 0x1C)
	local virtual = ok and data and data .. "\\VirtualStore" .. path:sub(3)
	file = virtual and io.open(virtual, "rb")
	if not file then return path end
	file:close()
	return virtual
end

-- Last resort without GDI+: a plain top-down 32-bit BMP.
function SS.writeBmp(rect, w, h, path)
	local header = ffi.new("uint8_t[54]", {0x42, 0x4D})
	local function put(at, value) ffi.copy(header+at, ffi.new("int32_t[1]", value), 4) end
	put(2, 54+w*h*4) put(10, 54) put(14, 40) put(18, w) put(22, -h) put(26, 0x200001) put(34, w*h*4)
	local file = assert(io.open(path, "wb"))
	local ok = file:write(ffi.string(header, 54))
	for y = 0, h-1 do
		if not ok then break end
		ok = file:write(ffi.string(rect.pixels+y*rect.pitch, w*4))
	end
	ok = file:close() and ok
	assert(ok, "BMP")
end

-- Save the selected rectangle to the first folder and format that work.
function SS.write(rect, w, h)
	local errors = {}
	local png = cfg.ss_png == 1
	for _, dir in ipairs(SS.dirs) do
		pcall(createDirectory, dir)
		local name = dir .. "\\sa_" .. os.date("%Y%m%d_%H%M%S_") .. tostring(getGameTimer())
		for _, format in ipairs(png and {"png", "jpg", "bmp"} or {"jpg", "png", "bmp"}) do
			local path = name .. "." .. format
			local ok, err = pcall(function()
				if format == "bmp" then SS.writeBmp(rect, w, h, path)
				else SS.encode(rect, w, h, format == "png", cfg.ss_quality, path) end
			end)
			local real = ok and SS.saved(path)
			if real then
				SS.dir, SS.last = real:match("^(.*)\\([^\\]+)$")
				return errors
			end
			errors[#errors+1] = path .. ": " .. tostring(err or "file is missing")
			os.remove(path)
		end
	end
	return errors, true
end

function SS.black(rect, w, h)
	for y = 0, h-1, math.max(1, math.floor(h/60)) do
		local row = ffi.cast("const uint32_t*", rect.pixels+y*rect.pitch)
		for x = 0, w-1, math.max(1, math.floor(w/80)) do
			if bit.band(row[x], 0xffffff) ~= 0 then return false end
		end
	end
	return true
end

-- Every source hands a locked 32-bit image to use(rect, width, height).
SS.sources = {}

function SS.withDevice(run)
	local device = ffi.cast("void***", getD3DDevicePtr())
	assert(device ~= nil, "D3D9")
	local surfaces, locked = {}
	local d3d = {device=device}
	function d3d.method(obj, slot, args)
		return ffi.cast("int (__stdcall*)(void*" .. args .. ")", obj[0][slot])
	end
	function d3d.surface(slot, args, ...)
		local out = ffi.new("void**[1]")
		local params = {...}
		params[#params+1] = out
		local hr
		if slot == 28 then -- CreateRenderTarget
			hr = d3d.method(device, slot, args)(device, params[1], params[2], params[3], 0, 0, 0, out, nil)
		elseif slot == 36 then -- CreateOffscreenPlainSurface, D3DPOOL_SYSTEMMEM
			hr = d3d.method(device, slot, args)(device, params[1], params[2], params[3], 2, out, nil)
		else
			hr = d3d.method(device, slot, args)(device, unpack(params))
		end
		assert(hr == 0 and out[0] ~= nil, "surface " .. slot .. " hr " .. tostring(hr))
		local obj = ffi.cast("void***", out[0])
		surfaces[#surfaces+1] = obj
		return obj
	end
	function d3d.target(w, h, format)
		return d3d.surface(28, ",unsigned,unsigned,int,int,unsigned,int,void***,void*", w, h, format)
	end
	function d3d.memory(w, h, format)
		return d3d.surface(36, ",unsigned,unsigned,int,int,void***,void*", w, h, format)
	end
	function d3d.lock(surface)
		local rect = ffi.new("SSRect")
		assert(d3d.method(surface, 13, ",SSRect*,void*,unsigned")(surface, rect, nil, 16) == 0, "LockRect")
		locked = surface
		assert(rect.pixels ~= nil and rect.pitch > 0, "pitch")
		return rect
	end
	local ok, err = pcall(run, d3d)
	if locked then d3d.method(locked, 14, "")(locked) end
	for i = #surfaces, 1, -1 do d3d.method(surfaces[i], 2, "")(surfaces[i]) end
	if not ok then error(err, 0) end
end

function SS.readTarget(use, slot)
	SS.withDevice(function(d3d)
		local device, method = d3d.device, d3d.method
		local image = slot == 18 and d3d.surface(18, ",unsigned,unsigned,int,void***", 0, 0, 0) -- GetBackBuffer
			or d3d.surface(38, ",unsigned,void***", 0) -- GetRenderTarget
		local d = ffi.new("SSDesc")
		assert(method(image, 12, ",SSDesc*")(image, d) == 0, "GetDesc")
		local w, h, format = d.width, d.height, d.format
		local function stretch(target)
			assert(method(device, 34, ",void*,void*,void*,void*,int")(device, image, nil, target, nil, 0) == 0, "StretchRect")
			image = target
		end
		if d.samples ~= 0 then stretch(d3d.target(w, h, format)) end
		-- 16-bit, 10-bit and BGR modes: the driver converts them to X8R8G8B8.
		if format ~= 21 and format ~= 22 then
			format = 22
			stretch(d3d.target(w, h, format))
		end
		local sys = d3d.memory(w, h, format)
		assert(method(device, 32, ",void*,void*")(device, image, sys) == 0, "GetRenderTargetData")
		use(d3d.lock(sys), w, h)
	end)
end

SS.sources[1] = {"back buffer", function(use) SS.readTarget(use, 18) end}
SS.sources[2] = {"render target", function(use) SS.readTarget(use, 38) end}

-- Client area of the game window in desktop coordinates.
function SS.client(d3d)
	local user = ffi.load("user32")
	local p = ffi.new("SSCreation")
	assert(d3d.method(d3d.device, 9, ",SSCreation*")(d3d.device, p) == 0 and p.window ~= nil, "window")
	assert(user.IsIconic(p.window) == 0, "minimized")
	local r, origin = ffi.new("int[4]"), ffi.new("int[2]")
	assert(user.GetClientRect(p.window, r) ~= 0 and r[2] > 0 and r[3] > 0, "GetClientRect")
	assert(user.ClientToScreen(p.window, origin) ~= 0, "ClientToScreen")
	return p.window, origin[0], origin[1], r[2], r[3]
end

-- Both screen copies show the previous frame, it already has our chat (SS.pending = 2).
SS.sources[3] = {"front buffer", function(use)
	SS.withDevice(function(d3d)
		local user = ffi.load("user32")
		local window, x, y, w, h = SS.client(d3d)
		local info = ffi.new("SSMonitor")
		info.size = ffi.sizeof(info)
		assert(user.GetMonitorInfoA(user.MonitorFromWindow(window, 2), info) ~= 0, "monitor")
		local sw, sh = info.right-info.left, info.bottom-info.top
		x, y = x-info.left, y-info.top
		assert(x >= 0 and y >= 0 and x+w <= sw and y+h <= sh, "window is partly off the screen")
		local sys = d3d.memory(sw, sh, 21)
		assert(d3d.method(d3d.device, 33, ",unsigned,void*")(d3d.device, 0, sys) == 0, "GetFrontBufferData")
		local rect = d3d.lock(sys)
		rect.pixels = rect.pixels + y*rect.pitch + x*4
		use(rect, w, h)
	end)
end}

SS.sources[4] = {"desktop", function(use)
	SS.withDevice(function(d3d)
		local user, gdi = ffi.load("user32"), ffi.load("gdi32")
		local _, x, y, w, h = SS.client(d3d)
		local screen = user.GetDC(nil)
		assert(screen ~= nil, "GetDC")
		local pixels, info = ffi.new("uint32_t*[1]"), ffi.new("int[10]", 40, w, -h, 0x200001)
		local dc = gdi.CreateCompatibleDC(screen)
		local bitmap = dc ~= nil and gdi.CreateDIBSection(dc, info, 0, pixels, nil, 0) or nil
		local ok, err = pcall(function()
			assert(bitmap ~= nil and pixels[0] ~= nil, "DIB")
			local old = gdi.SelectObject(dc, bitmap)
			local copied = gdi.BitBlt(dc, 0, 0, w, h, screen, x, y, 0xCC0020)
			gdi.GdiFlush()
			gdi.SelectObject(dc, old)
			assert(copied ~= 0, "BitBlt")
			local rect = ffi.new("SSRect")
			rect.pitch, rect.pixels = w*4, ffi.cast("unsigned char*", pixels[0])
			use(rect, w, h)
		end)
		if bitmap ~= nil then gdi.DeleteObject(bitmap) end
		if dc ~= nil then gdi.DeleteDC(dc) end
		user.ReleaseDC(nil, screen)
		if not ok then error(err, 0) end
	end)
end}

-- nil, or the reason for the player. All details go to moonloader.log.
function SS.capture()
	local device = ffi.cast("void***", getD3DDevicePtr())
	if device == nil or ffi.cast("int (__stdcall*)(void*)", device[0][3])(device) ~= 0 then
		return "Снимок не сделан: игра была свёрнута или меняла разрешение.\nРазверните игру и попробуйте ещё раз."
	end
	local first = SS.dirs[1]
	-- The second round accepts a black picture: the scene itself may be black.
	for round = 1, 2 do
		for _, source in ipairs(SS.sources) do
			local saved, failed, errors
			local ok, err = pcall(source[2], function(rect, sw, sh)
				if round == 1 and SS.black(rect, sw, sh) then error("black picture", 0) end
				local x, y, w, h = SS.bounds(sw, sh)
				rect.pixels = rect.pixels + y*rect.pitch + x*4
				errors, failed = SS.write(rect, w, h)
				saved = not failed
			end)
			for _, e in ipairs(errors or {}) do log("FastSS: %s", e) end
			if not ok then log("FastSS: %s: %s", source[1], tostring(err)) end
			if saved then return end
			if failed then
				return "Снимок не сохранён: Windows не даёт записать файл.\nПроверьте место на диске и доступ к папке " .. first
					.. "\nАнтивирус или «Контролируемый доступ к папкам» могут блокировать игру."
			end
		end
	end
	return "Снимок не сделан: видеодрайвер не отдал картинку.\nВключите оконный режим, отключите ReShade и оверлеи, затем попробуйте ещё раз."
end

function SS.camera(on, owned)
	if not on then
		if SS.cam then restoreCameraJumpcut() end
		SS.cam = nil
		return
	end
	local x,y,z = getActiveCameraCoordinates()
	local tx,ty,tz = getActiveCameraPointAt()
	local dx, dy = tx-x, ty-y
	SS.cam = {x=x, y=y, z=z, yaw=math.atan2(dy, dx),
		pitch=math.atan2(tz-z, math.sqrt(dx*dx+dy*dy)), owned=owned, tick=localClock()}
end

function SS.fly(blocked, now)
	local c = SS.cam
	local dt = math.min(0.1, math.max(0, now-c.tick))
	c.tick = now
	if not blocked and not c.lock then
		local dx,dy = getPcMouseMovement()
		local k = cfg.ss_sensitivity * 0.00025
		c.yaw = c.yaw - dx*k
		c.pitch = math.max(-1.55, math.min(1.55, c.pitch - dy*k))
		local function axis(a,b) return (isKeyDown(a) and 1 or 0) - (isKeyDown(b) and 1 or 0) end
		local speed = cfg.ss_speed * dt
		local f, r = axis(73,75)*speed, axis(76,74)*speed
		c.x = c.x + f*math.cos(c.yaw) + r*math.sin(c.yaw)
		c.y = c.y + f*math.sin(c.yaw) - r*math.cos(c.yaw)
		c.z = c.z + axis(79,85)*speed
	end
	local h = math.cos(c.pitch)*10
	setFixedCameraPosition(c.x, c.y, c.z, 0, 0, 0)
	pointCameraAtPoint(c.x+h*math.cos(c.yaw), c.y+h*math.sin(c.yaw), c.z+10*math.sin(c.pitch), 2)
end

-- Chat++ keeps the history in CChat and only draws through its line renderer,
-- so the SA-MP history and display mode work with it. But the clickable line
-- rectangles (+D24B4) and the hovered line (+D24C8) survive hiding the chat:
-- a highlight and a menu of invisible lines would appear over our frame.
-- Emptying them is what the plugin does itself before every redraw (+5AD8).
function SS.hideChatpp()
	local base = getModuleHandle and getModuleHandle("Chat++.asi")
	if not base or base == 0 or not isMemoryOk(base, 0x200) then return end
	local read = memory.getuint32
	local pe = read(base+0x3C)
	-- Only the inspected x86 build: SizeOfImage, time stamp and the singleton getter.
	if pe > 0x180 or read(base+pe) ~= 0x4550 or read(base+pe+8) ~= 0x669284AE or read(base+pe+0x50) ~= 0xD8000
		or not isMemoryOk(base+0x3DFE, 5) or read(base+0x3DFF) ~= base+0xD2210
		or not isMemoryOk(base+0xD24B4, 0x18) then return end
	memory.setuint32(base+0xD24C0, read(base+0xD24BC))
	memory.setuint32(base+0xD24C8, 0xFFFFFFFF)
end

-- _chat.asi replaces CChat::AddEntry, but its ImGui renderer still respects
-- CChat::m_nMode. Read the active room only while drawing our own frame.
function SS.asiHistory()
	local base = getModuleHandle and getModuleHandle("_chat.asi")
	if not base or base == 0 or not isMemoryOk(base, 0x200) then return end
	local read = memory.getuint32
	-- Only the inspected x86 build. Check PE header and relocated references
	-- in the draw routine before following any plugin-owned pointers.
	if read(base+0x3C) ~= 0x118 or read(base+0x118) ~= 0x4550
		or read(base+0x120) ~= 0x6665C99A or read(base+0x168) ~= 0x146000
		or not isMemoryOk(base+0x1069D, 0x38)
		or read(base+0x1069D) ~= base+0x115224 or read(base+0x106D1) ~= base+0x1152F4
		or not isMemoryOk(base+0x1151A0, 0x164) then return end

	-- MSVC deque of room pointers, four pointers per block (draw at +106A7).
	local active = read(base+0x1151A0)
	local rooms, size = read(base+0x1152F4), read(base+0x1152F8)
	local first, count = read(base+0x1152FC), read(base+0x115300)
	if active >= count or count > size*4 or size > 4096 or not isMemoryOk(rooms, size*4) then return end
	local index = (first+active) % (size*4)
	local block = read(rooms+math.floor(index/4)*4)
	if not isMemoryOk(block, 16) then return end
	local room = read(block+index%4*4)
	if not isMemoryOk(room, 0x40) then return end

	-- Room deque has one 64-byte message per block (draw at +14039).
	local entries, capacity = read(room+0x30), read(room+0x34)
	local start, lines = read(room+0x38), read(room+0x3C)
	if lines > capacity or capacity > 4096 or (lines > 0 and not isMemoryOk(entries, capacity*4)) then return end
	return function(i)
		local slot = (start+lines-1 - (99-i)) % capacity -- SA-MP index 99 is newest
		local entry = read(entries+slot*4)
		if not isMemoryOk(entry, 0x40) then return end
		-- UTF-8 std::string at +24, inline up to 15 bytes.
		local len, cap = read(entry+0x34), read(entry+0x38)
		if len == 0 or len > 4096 or len > cap then return end
		local ptr = entry+0x24
		if cap > 15 then
			ptr = read(ptr)
			if not isMemoryOk(ptr, len) then return end
		end
		local text = ffi.string(ffi.cast("const char*", ptr), len)
		local color = read(entry+0x3C)
		-- The plugin flattens type 2 into "%s: {%06x}%s" at +11F30.
		local prefix, hex, body = text:match("^([%w_%.%[%]%(%)%$@=%-]+:) {(%x%x%x%x%x%x)}(.*)$")
		if prefix then return body, prefix, tonumber(hex,16), color end
		return text, "", color
	end, math.max(0, 100-lines), base
end

-- The two ImGui builds have different ImFont layouts. Borrow only the live
-- DX9 texture and glyph quads, never pass a plugin font to mimgui or retain
-- any pointers across frames (device reset, font change, plugin unload).
function SS.asiFont(base)
	local read = memory.getuint32
	if not isMemoryOk(base+0x2B6A4,4) or read(base+0x2B6A4) ~= base+0x115254 then return end
	local ctx = read(base+0x115254)
	if not isMemoryOk(ctx,0x90) then return end
	local atlas = read(ctx+0x8C)
	if not isMemoryOk(atlas,0x40) or read(atlas+0x34) < 2 then return end
	local texture, fonts = read(atlas+4), read(atlas+0x3C)
	if not isMemoryOk(texture,4) or not isMemoryOk(fonts,8) then return end

	-- FindGlyph (+67DB0) uses 32-bit indices, 40 bytes per glyph.
	local function lookup(font)
		if not isMemoryOk(font,0x34) or read(font+0x30) ~= atlas then return end
		local n, index = read(font+0x14), read(font+0x1C)
		local count, data = read(font+0x20), read(font+0x28)
		if n < 128 or n > 0x110000 or count < 1 or count > 0x110000
			or not isMemoryOk(index,n*4) or not isMemoryOk(data,count*40) then return end
		index = ffi.cast("const uint32_t*", index)
		data = ffi.cast("const SSGlyph*", data)
		return function(code)
			local i = code < n and index[code] or count
			if i < count then return data[i] end
		end
	end
	local fill, stroke = lookup(read(fonts)), lookup(read(fonts+4))
	local size = fill and memory.getfloat(read(fonts)+0x10)
	local step = memory.getfloat(base+0x1151AC)
	if not (fill and stroke and size >= 10 and size <= 72 and step >= size and step <= size+8) then return end
	return {texture=ffi.cast("void*",texture), fill=fill, stroke=stroke, size=size, step=step}
end

-- SA-MP 0.3.7 CFonts::Reset (+67200) uses a positive GDI cell height,
-- ANTIALIASED_QUALITY, and bold unless fontweight is 1. /fontsize changes
-- the live CChat height even before the settings are written to disk.
function SS.nativeStyle(sw)
	local live
	local chat = sampGetChatInfoPtr and tonumber(sampGetChatInfoPtr())
	if chat and isMemoryOk(chat,0x63EA) then
		local h = memory.getuint32(chat+0x63E2)
		if h >= 8 and h <= 48 then live = h end
	end
	if SS.native and SS.native.live == live and SS.native.sw == sw then return SS.native end
	local face, weight, delta = "Arial", 700, 0
	local file = io.open(getFolderPath(5) .. "\\GTA San Andreas User Files\\SAMP\\sa-mp.cfg", "r")
	if file then
		for line in file:lines() do
			local key, value = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
			if key == "fontface" and value ~= "" then face = value
			elseif key == "fontweight" and tonumber(value) == 1 then weight = 400
			elseif key == "fontsize" then delta = math.max(-3, math.min(5, tonumber(value) or 0)) end
		end
		file:close()
	end
	local height = live or (sw < 1024 and 14 or sw < 1400 and 16 or sw < 1600 and 18 or 20) + 2*math.floor(delta)
	return {sw=sw, live=live, size=height, step=height+1, face=face, weight=weight, hd=sw > 1280}
end

-- Rasterize the complete Windows-1251 repertoire into one managed texture.
-- The lower half holds SA-MP's four/eight black outline offsets (+638A0).
-- This keeps the background draw list below its 16-bit index limit.
function SS.makeFont(style, imgui)
	local gdi = ffi.load("gdi32")
	local size = style.size
	local cell = size <= 24 and 32 or 64
	local w, h = cell*16, cell*32
	local pixels = ffi.new("uint32_t*[1]")
	local info = ffi.new("int[10]", 40, w, -h, 0x200001)
	local dc = gdi.CreateCompatibleDC(nil)
	if dc == nil then return end
	local bitmap = gdi.CreateDIBSection(dc,info,0,pixels,nil,0)
	local font = gdi.CreateFontA(size,0,0,0,style.weight,0,0,0,1,0,0,4,0,style.face)
	local glyphs, outlines = {}, {}
	if bitmap ~= nil and font ~= nil then
		local oldFont = gdi.SelectObject(dc,font)
		local oldBitmap = gdi.SelectObject(dc,bitmap)
		gdi.SetBkMode(dc,1)
		gdi.SetTextColor(dc,0xffffff)
		local offsets = style.hd and {{0,-2},{-1,-1},{1,-1},{0,2},{-1,1},{1,1},{-2,0},{2,0}}
			or {{0,-1},{0,1},{-1,0},{1,0}}
		local ch, extent = ffi.new("uint16_t[1]"), ffi.new("int[2]")
		for b = 32, 255 do
			local x, y = b%16*cell, math.floor(b/16)*cell
			ffi.C.MultiByteToWideChar(1251,0,string.char(b),1,ch,1)
			gdi.GetTextExtentPoint32W(dc,ch,1,extent)
			local width = math.min(cell,extent[0]+8)
			local function quad(top)
				return {advance=extent[0], x0=-4, y0=-4, x1=width-4, y1=size+4,
					u0=x/w, v0=top/h, u1=(x+width)/w, v1=(top+size+8)/h}
			end
			glyphs[ch[0]], outlines[ch[0]] = quad(y), quad(y+h/2)
			gdi.TextOutW(dc,x+4,y+4,ch,1)
			for _,offset in ipairs(offsets) do
				gdi.TextOutW(dc,x+4+offset[1],y+4+h/2+offset[2],ch,1)
			end
		end
		gdi.GdiFlush()
		gdi.SelectObject(dc,oldBitmap)
		gdi.SelectObject(dc,oldFont)
	end
	if font ~= nil then gdi.DeleteObject(font) end
	gdi.DeleteDC(dc)
	if bitmap == nil then return end
	-- Uncompressed top-down BGRA TGA. mimgui owns and releases the texture.
	local tga = ffi.new("uint8_t[?]",18+w*h*4)
	tga[2], tga[13], tga[15], tga[16], tga[17] = 2, w/256, h/256, 32, 0x28
	local out = ffi.cast("uint32_t*",tga+18)
	for i = 0, w*h-1 do out[i] = bit.bor(0xffffff,bit.lshift(pixels[0][i],24)) end
	gdi.DeleteObject(bitmap)
	if not glyphs[63] then return end
	style.texture = imgui.CreateTextureFromFileInMemory(tga,ffi.sizeof(tga))
	style.fill = function(code) return glyphs[code] or glyphs[63] end
	style.stroke = function(code) return outlines[code] or outlines[63] end
	return style
end

-- bw-gm sends RP through SendClientMessage. Match the envelope before looking
-- at the body. Only the unmarked /me and generated actions need colour hints.
function SS.kind(text, prefix, color, utf8)
	local line = text:gsub("{%x%x%x%x%x%x}", ""):match("^%s*(.-)%s*$")
	if utf8 ~= false then
		-- Only Cyrillic is needed for the patterns below. Leave other UTF-8 intact.
		line = line:gsub("\208([\144-\191])", function(c) return string.char(c:byte()+48) end)
			:gsub("\209([\128-\143])", function(c) return string.char(c:byte()+112) end)
	end
	if prefix and prefix ~= "" then
		if line:match("^%(%(") or line:match("^%[OOC%]") then return "ooc" end
		return "player"
	end
	local rgb = bit.band(color or 0, 0xffffff)
	if line:match("^%(%(") or line:match("^%* %(%(") or line:match("^%[OOC%]")
		or line:match("^%[A%-%d+%] [^:]+%[%d+%]:") or line:match("^%[GM%-%d+%] [^:]+%[%d+%]:")
		or line:match("^%[REPORT%] .+ подал репорт%(")
		or line:match("^Ответ от администратора .+%[%d+%]:") or line:match("^Администратор .+%[%d+%]:")
		or rgb == 0x96c23a and line:match("^%[A%] %S+:")
		or line:match("^%[Лобби%] [^:]+:") or line:match("^%[Красные%] [^:]+:") or line:match("^%[Синие%] [^:]+:") then
		return "ooc"
	end
	if line:match("^Объявление[%s:]") or line:match("^%[Объявление%]") or line:match("^%[Реклама%]") then
		return "ads"
	end
	local body = line:gsub("^%[Транспорт%] ", ""):gsub("^%[A%] ", "")
	if body:match("^%[CH%-%d+%] ") or body:match("^%[CH%-%d+; S%-%d+%] ") or body:match("^%[D%] %[[^%]]+%] ")
		or body:match("^%[В эфир%] ") or rgb == 0x52ab37 and line:match("^%[[^%]]+%] ")
		or body:match("^%[Телефон%] Сообщение [^:]+:") or line:match("^%[A%] Сообщение от [^:]+:")
		or body:match("^Вызов с номера %d+:") or body:match("^Вызов от лица свидетеля%(.+%):")
		or body:match("^%[ CCTV %]:") then return "rp" end

	body = body:gsub("^%[Телефон[^%]]*%] ", ""):gsub("^%[Таксофон[^%]]*%] ", "")
		:gsub("^%[Рация[^%]]*%] ", ""):gsub("^%[Рупор%] ", ""):gsub("^%[Микрофон%] ", "")
	local head = body:match("^([^:]+):")
	if head and #head <= 72 and not head:find("^[%[|]") and
		(head:match(" говорит$") or head:match(" говорит .+") or head:match(" кричит$")
		or head:match(" кричит в .+") or head:match(" шепчет$") or head:match(" шепчет .+")
		or head == "Кто-то на фоне" or head == "Крик" or head:match("^Крик в ")) then return "rp" end

	-- tChatName replaces underscores with spaces. /fnick may be a single
	-- arbitrary word, so custom-colour actions cannot always be distinguished.
	local name = "[A-Z][a-zA-Z'-]+[ _][A-Z][a-zA-Z'-]+"
	if rgb == 0xc2a2da or line:match("^" .. name .. " .+") or line:match("^%* " .. name .. " .+")
		or line:match(" %(" .. name .. "%)$") or line:match("^%*%* .+ %(%d+%)$")
		or line:match('^".-" %- сказал .+, ') or line:match('^".-" %- сказала .+, ')
		or line:match("^Кто%-то ") or line:match(" %(Кто%-то за дверью%)$") or line:match("^Голос из багажника:") then return "rp" end
	return "server"
end

-- Overlay asks for up to 100 kinds per frame, the history rarely changes.
function SS.visible(group, utf8)
	if not group.kind then
		local key = (group.color or 0) .. "\1" .. group.prefix .. "\1" .. group.text
		if not SS.kinds or SS.kindCount > 400 then SS.kinds, SS.kindCount = {}, 0 end
		if not SS.kinds[key] then
			SS.kinds[key], SS.kindCount = SS.kind(group.text, group.prefix, group.color, utf8), SS.kindCount+1
		end
		group.kind = SS.kinds[key]
	end
	return cfg["ss_" .. (group.kind == "player" and "players" or group.kind)] == 1
end

-- Zmsg_MakeString adds " …" and "[{RRGGBB}]… ". Classify the whole message,
-- including a /do author on the last line, even when PgUp cuts through it.
function SS.messages(history, oldest, utf8)
	local entries, group = {}, nil
	local mark = utf8 and "\226\128\166" or "\133"
	for i = oldest, 99 do
		local text, prefix, color, nick = history(i)
		if text and text ~= "" then
			prefix = prefix or ""
			local tail = text:match("^%s*{%x%x%x%x%x%x}" .. mark .. " (.*)$") or text:match("^" .. mark .. " (.*)$")
			if tail and group and group.more and group.color == color and prefix == "" then
				group.text = group.text:sub(1,-#mark-2) .. " " .. tail
			else
				group = {text=text, prefix=prefix, color=color}
			end
			group.more = text:sub(-#mark-1) == " " .. mark
			entries[i] = {text=text, prefix=prefix, color=color, nick=nick, group=group}
		else
			group = nil
		end
	end
	return entries
end

function SS.fitScale(scale, size, width, longest)
	if longest*scale <= width then return scale end
	return math.min(scale, math.max(12/size, width/longest))
end

-- Decode only after filtering. ASI strings are already UTF-8, while the
-- native SA-MP buffer contains CP1251 (including 0x95 for the bullet).
function SS.glyphs(font, codepage, text, prefix, color, nick)
	local codes, colors, advances = {}, {}, {}
	local wide = ffi.new("uint16_t[?]", #text+#prefix+1)
	local function part(str,rgb)
		rgb = rgb or 0xffffff
		for chunk, hex in (str .. "{000000}"):gmatch("(.-){(%x%x%x%x%x%x)}") do
			if chunk ~= "" then
				local col = 0xff000000 + rgb%256*65536 + bit.band(rgb,0xff00) + bit.band(bit.rshift(rgb,16),255)
				local n = ffi.C.MultiByteToWideChar(codepage,0,chunk,#chunk,wide,#chunk)
				local i = 0
				while i < n do
					local code = wide[i]
					i = i+1
					if code >= 0xD800 and code < 0xDC00 and i < n then
						code = 0x10000+(code-0xD800)*1024+wide[i]-0xDC00
						i = i+1
					end
					if code ~= 13 then
						local glyph = font.fill(code) or font.fill(63)
						local j = #codes+1
						codes[j], colors[j], advances[j] = code, col, glyph and glyph.advance or 0
					end
				end
			end
			rgb = tonumber(hex,16)
		end
	end
	if prefix ~= "" then
		part(prefix,nick)
		-- CChat leaves five pixels after the nick; ASI stores a real space.
		if codepage == 1251 then advances[#codes] = 5 end
	end
	part(text,color)
	local current, longest = 0, 0
	for i, width in ipairs(advances) do
		current = codes[i] == 10 and 0 or current + width
		longest = math.max(longest,current)
	end
	return codes, colors, advances, longest
end

function SS.wrap(codes, colors, advances, width)
	local lines, start = {}, 1
	while start <= #codes do
		local i, used, space = start, 0
		while i <= #codes and codes[i] ~= 10 do
			if codes[i] == 32 then space = i end
			if i > start and used+advances[i] > width then break end
			used, i = used+advances[i], i+1
		end
		local last = i-1
		if codes[i] == 10 then
			i = i+1
		elseif i <= #codes and space and space > start then
			last, i = space-1, space+1
			while codes[i] == 32 do i = i+1 end
		end
		lines[#lines+1] = {first=start, last=last, codes=codes, colors=colors, advances=advances}
		start = i
	end
	return lines
end

function SS.drawChat(dl, v, font, lines, x, y, scale)
	local a, b, uv, uv2 = v(0,0), v(0,0), v(0,0), v(0,0)
	dl:PushTextureID(font.texture)
	for i = #lines, 1, -1 do
		local line = lines[i]
		-- Compensate for float32 rounding of fractional steps (e.g. 21+21/18).
		local top = math.floor(y+(#lines-i)*font.step*scale+0.0001)
		-- Reserve room for frame decorations and hints on 16-bit mimgui.
		if dl.VtxBuffer.Size + (line.last-line.first+1)*8 > 63000 then break end
		for pass = SS.mode == 1 and 2 or 1, 2 do
			local lookup, pos = pass == 1 and font.stroke or font.fill, x
			for j = line.first, line.last do
				local code = line.codes[j]
				local g = lookup(code) or lookup(63)
				if code ~= 32 and g and g.x1 > g.x0 and g.y1 > g.y0 then
					local col = pass == 1 and 0xff000000 or line.colors[j]
					if pass == 2 and g.flags and bit.band(g.flags,1) ~= 0 then col = 0xffffffff end
					a.x, a.y = pos+g.x0*scale, top+g.y0*scale
					b.x, b.y = pos+g.x1*scale, top+g.y1*scale
					uv.x, uv.y, uv2.x, uv2.y = g.u0, g.v0, g.u1, g.v1
					dl:AddImage(font.texture,a,b,uv,uv2,col)
				end
				pos = pos+line.advances[j]*scale
			end
		end
	end
	dl:PopTextureID()
end

function SS.syncChat()
	if SS.frame or SS.pending then
		if SS.mode == nil then SS.mode = sampGetChatDisplayMode() end
		sampSetChatDisplayMode(0)
		SS.hideChatpp()
	elseif SS.mode ~= nil then
		sampSetChatDisplayMode(SS.mode)
		SS.mode = nil
	end
end

function SS.stopDrag()
	if SS.drag then saveConfig() end
	SS.drag, SS.edit = nil, false
end

function SS.notify(text, success)
	SS.notice, SS.untilTime, SS.success = text, localClock() + (success and 8 or text:find("\n",1,true) and 12 or 4), success
end

function SS.toggleFrame()
	SS.stopDrag()
	SS.frame, SS.scroll = not SS.frame, 0
	SS.syncChat()
	if SS.frame then
		if cfg.ss_auto == 1 and not SS.cam then SS.camera(true, true) end
	elseif SS.cam and SS.cam.owned then
		SS.camera(false)
	end
end

function SS.reset()
	SS.stopDrag()
	SS.notice = nil
	SS.frame, SS.pending, SS.scroll = false, nil, 0
	if SS.open then SS.open[0] = false end
	SS.camera(false)
	if isSampAvailable() then SS.syncChat() else SS.mode = nil end
end

-- Открыто ли какое-нибудь окно скрипта
function SS.menus()
	return SS.open and (menuOpen[0] or SS.open[0] or UI.news[0])
end

function SS.closeMenus()
	menuOpen[0], SS.open[0], UI.news[0] = false, false, false
end

function SS.shoot()
	if SS.pending then return end
	SS.stopDrag()
	SS.closeMenus()
	SS.pending, SS.ready, SS.at = 2, false, localClock()
	SS.syncChat()
end

function SS.present()
	if not SS.ready or not SS.pending then return end
	SS.ready = false
	SS.pending = SS.pending - 1
	if SS.pending > 0 then return end
	local ok, problem = pcall(SS.capture)
	SS.pending = nil
	SS.syncChat()
	if not ok then
		log("FastSS: %s", tostring(problem))
		problem = "Снимок не сделан из-за ошибки скрипта.\nПодробности в файле moonloader\\moonloader.log"
	end
	SS.notify(problem or "Сохранено: " .. SS.dir .. "\\" .. SS.last, not problem)
end

function SS.move(x, y)
	local w,h = getScreenResolution()
	setConfig("ss_x", math.max(-cfg.ss_left, math.min(math.min(w,cfg.ss_width)-80-cfg.ss_left, x)))
	setConfig("ss_y", math.max(-cfg.ss_top, math.min(math.min(h,cfg.ss_height)-(SS.lineHeight or 22)-cfg.ss_top, y)))
	saveConfig()
end

-- Клавиши, которые заняты игрой, SA-MP или самим FastSS: Tab, Enter, Shift/Ctrl/Alt, Esc, пробел,
-- PgUp/PgDn, Home, стрелки, Win, F6, ~ и буквы управления, чата, камер и сервера (Y, N, H)
SS.reserved = {}
for _, key in ipairs({9, 13, 16, 17, 18, 27, 32, 33, 34, 36, 37, 38, 39, 40, 91, 92, 117, 160, 161, 162, 163, 164, 165, 192}) do
	SS.reserved[key] = true
end
for c in ("WASDFTIJKLOUYNHGCQEV"):gmatch(".") do SS.reserved[c:byte()] = true end

function SS.keyName(name)
	local key = cfg["key_" .. name]
	if key == 0 then return "не назначена" end
	local ok, vkeys = pcall(require, "vkeys")
	return ok and vkeys.id_to_name(key) or "код " .. key
end

function SS.keyLabel(text, name)
	return cfg["key_" .. name] == 0 and text or text .. " (" .. SS.keyName(name) .. ")"
end

-- Клавишу другого действия не дублируем: действия меняются клавишами
function SS.assign(name, key)
	if SS.reserved[key] then return false end
	name = "key_" .. name
	for other in pairs(CONFIG) do
		if key ~= 0 and other ~= name and other:find("^key_") and cfg[other] == key then
			setConfig(other, cfg[name])
		end
	end
	setConfig(name, key)
	return true
end

-- Ждём клавишу для SS.bind (кнопка в меню). С 5: левая, правая и средняя кнопки мыши нужны игре
function SS.waitKey()
	for key = 5, 254 do
		if wasKeyPressed(key) then
			if SS.assign(SS.bind, key == 8 and 0 or key) then
				SS.bind = nil
			else
				SS.notify("Эта клавиша занята игрой. Выберите другую.")
			end
			return
		end
	end
end

function SS.tick(now)
	if SS.pending and now - SS.at > 5 then
		SS.pending = nil
		SS.syncChat()
		SS.notify("Снимок не сделан: игра не рисовала кадры, например была свёрнута.\nРазверните игру и попробуйте ещё раз.")
	end
	local busy = sampIsChatInputActive() or sampIsDialogActive() or sampIsScoreboardOpen() or isSampfuncsConsoleActive()
	local menus = SS.menus()
	if not menus then SS.bind, UI.wantText = nil, false end
	if SS.bind then return SS.waitKey() end
	-- F1-F24 работают и при курсоре другого скрипта или сервера, буквы - нет: ими могут печатать.
	-- С Alt не срабатываем: Alt+F9 и подобные - запись NVIDIA/AMD, Alt - правка рамки
	local free = not sampIsCursorActive()
	if menus then free = not UI.wantText end
	local function pressed(name)
		local key = cfg["key_" .. name]
		return key ~= 0 and not busy and not SS.pending and not isKeyDown(0x12)
			and (free or key >= 0x70 and key <= 0x87) and wasKeyPressed(key)
	end
	if not SS.open then
		if pressed("menu") or pressed("frame") then toggleMenu() end -- поставит mimgui
		return
	end
	if pressed("menu") then
		menuOpen[0] = false
		SS.open[0] = not SS.open[0]
	end
	if pressed("frame") then
		if not (menus and SS.frame) then SS.toggleFrame() end
		SS.closeMenus()
	end
	if pressed("cam") then SS.camera(not SS.cam) end
	if pressed("format") then
		setConfig("ss_png", 1-cfg.ss_png)
		saveConfig()
		if not SS.frame then chat(cfg.ss_png == 1 and "FastSS PNG" or "FastSS JPEG") end
	end
	if (SS.cam or SS.frame) and pressed("lock") then
		if not SS.cam then SS.camera(true, true) end
		SS.cam.lock = not SS.cam.lock
	end
	if pressed("shot") then SS.shoot() end
	SS.edit = SS.frame and not busy and not SS.menus() and not SS.pending and isKeyDown(0x12)
	if not SS.edit and SS.drag then SS.stopDrag() end
	local blocked = busy or SS.menus() or SS.pending or SS.edit or sampIsCursorActive()
	if not blocked and SS.frame then
		local step, x, y = cfg.ss_step, cfg.ss_x, cfg.ss_y
		if wasKeyPressed(37) then SS.move(x-step, y) end
		if wasKeyPressed(39) then SS.move(x+step, y) end
		if wasKeyPressed(38) then SS.move(x, y-step) end
		if wasKeyPressed(40) then SS.move(x, y+step) end
		if wasKeyPressed(36) then SS.move(0, 0) end
		if wasKeyPressed(33) then SS.scroll = math.min(99, SS.scroll+cfg.ss_lines) end
		if wasKeyPressed(34) then SS.scroll = math.max(0, SS.scroll-cfg.ss_lines) end
	end
	if SS.cam then SS.fly(blocked, now) end
end

------------------------------------------------------------------------------------------
-- Вид от первого лица, как в мобильном клиенте (CFirstPerson.cpp). Камера игры считается как обычно
-- (прицел, столкновения, управление), после этого точка обзора переносится в голову педа, а перед
-- следующим расчётом возвращается. Точку и направление пишем и в активную CCam: из них игра считает
-- выстрел, а SA-MP - синхронизацию прицела, поэтому пуля летит в перекрестье и для сервера тоже.
-- Адреса и смещения сверены с gta_sa.exe 1.0 US.
------------------------------------------------------------------------------------------

do
	local fp = { yaw = 0, pitch = 0, lookAt = 0, hooks = {} }
	SS.fp = fp

	-- Общая память: сюда пишет tick, отсюда читают перехваты
	local SHARED = [[typedef struct {
		uint32_t ped, process, preRender, onProcess, onPreRender, restore;
		float yaw, pitch, forward, up;
		char error[256];
	} SFRPFirstPerson;]]
	ffi.cdef(SHARED)
	ffi.cdef[[
		void* sfrp_newstate(void) __asm__("luaL_newstate");
		void sfrp_openlibs(void*) __asm__("luaL_openlibs");
		int sfrp_loadbuffer(void*, const char*, size_t, const char*) __asm__("luaL_loadbuffer");
		void sfrp_pushnumber(void*, double) __asm__("lua_pushnumber");
		void sfrp_pushstring(void*, const char*) __asm__("lua_pushstring");
		int sfrp_pcall(void*, int, int, int) __asm__("lua_pcall");
		const char* sfrp_tolstring(void*, int, size_t*) __asm__("lua_tolstring");
		void sfrp_close(void*) __asm__("lua_close");
	]]
	local S = ffi.new("SFRPFirstPerson")

	-- Перехваты живут в отдельном состоянии Lua. В своём нельзя: LuaJIT выполнил бы обратный вызов в
	-- корутине, которая последней обращалась к ffi, - то есть в main() или в потоке mimgui, спящих в wait, и
	-- они бы уже не проснулись. Функция уходит туда через string.dump: внешние локальные и функции
	-- MoonLoader ей недоступны
	local function native(shared, types)
		local ffi, bit = require("ffi"), require("bit")
		jit.off()
		ffi.cdef(types)
		local S = ffi.cast("SFRPFirstPerson*", shared)

		local CAMERA = 0xB6F028                 -- TheCamera
		local CAMS, CAM_SIZE = 0x174, 0x238     -- CCam m_aCams[3]
		local CAM_LOOK = 0x07                   -- u8 x3: смотрим назад, влево, вправо
		local CAM_MODE = 0x0C
		local CAM_FRONT = 0x190                 -- Front, за ним Source
		local CAM_TARGET = 0x21C
		local CAMERA_RW, CAMERA_MATRIX = 0x954, 0x974
		local PLACE_MATRIX = 0x14               -- CPlaceable::m_matrix
		local PED_FLAGS, PED_VEHICLE = 0x46D, 0x58C
		local RW_NEAR = 0x80
		local NEAR = 0.1
		-- Обычные камеры: за педом, прицел, прицел из машины; за машиной. Снайперский прицел, камеру сервера,
		-- бампер и наблюдение не трогаем
		local FOOT_MODES = { [4] = true, [53] = true, [55] = true }
		local CAR_MODES = { [3] = true, [18] = true, [22] = true }


		local calcDerived = ffi.cast("void(__thiscall*)(void*, bool, bool)", 0x5150E0)
		local copyToRw = ffi.cast("void(__thiscall*)(void*, bool)", 0x50AFA0)
		local setNear = ffi.cast("void*(__cdecl*)(void*, float)", 0x7EE1D0)
		local getHierarchy = ffi.cast("void*(__cdecl*)(void*)", 0x734A40)
		local getBoneIndex = ffi.cast("int(__cdecl*)(void*, int)", 0x7C51A0)

		local getBonePosition = ffi.cast("void(__thiscall*)(void*, float*, int, bool)", 0x5E4280)

		local function u8(address) return ffi.cast("uint8_t*", address)[0] end
		local function u16(address) return ffi.cast("uint16_t*", address)[0] end
		local function u32(address) return ffi.cast("uint32_t*", address)[0] end

		local function ptr(address)
			return ffi.cast("void*", address)
		end

		local function floats(address)
			return ffi.cast("float*", address)
		end

		-- Матрица: оси в [0..2], [4..6], [8..10], позиция в [12..14]
		local function toWorld(m, l)
			return m[12] + m[0]*l[1] + m[4]*l[2] + m[8]*l[3],
				m[13] + m[1]*l[1] + m[5]*l[2] + m[9]*l[3],
				m[14] + m[2]*l[1] + m[6]*l[2] + m[10]*l[3]
		end

		local function toLocal(m, x, y, z)
			x, y, z = x - m[12], y - m[13], z - m[14]
			return { x*m[0] + y*m[1] + z*m[2], x*m[4] + y*m[5] + z*m[6], x*m[8] + y*m[9] + z*m[10] }
		end

		-- Взгляд из машины: поворот вокруг её "вверх", затем наклон. Возвращает взгляд и верх
		local function carView(m, yaw, pitch)
			local cy, sy, cp, sp = math.cos(yaw), math.sin(yaw), math.cos(pitch), math.sin(pitch)
			local front, up = {}, {}
			for i = 0, 2 do
				local flat = m[4+i]*cy - m[i]*sy
				front[i+1] = flat*cp + m[8+i]*sp
				up[i+1] = m[8+i]*cp - flat*sp
			end
			return front, up
		end
		do
			local m = ffi.new("float[16]", {0,1,0,0, -1,0,0,0, 0,0,1,0, 5,6,7,1}) -- повёрнута на 90 градусов влево
			local x, y, z = toWorld(m, {1, 2, 3})
			local l = toLocal(m, x, y, z)
			assert(x == 3 and y == 7 and z == 10 and l[1] == 1 and l[2] == 2 and l[3] == 3)
			local f = carView(m, math.pi/2, 0) -- влево от взгляда на -X - это -Y
			assert(math.abs(f[1]) < 1e-6 and math.abs(f[2] + 1) < 1e-6)
			local down, up = carView(m, 0, -math.pi/2)
			assert(math.abs(down[3] + 1) < 1e-6 and math.abs(up[1] + 1) < 1e-6)
		end

		local fp = {}

		-- Возвращаем игре её камеру: следующий расчёт отталкивается от прежних точки и ближней плоскости
		local function restore()
			local s = fp.saved
			if not s then return end
			fp.saved = nil
			local cam = floats(s.cam)
			local same = true
			for i = 0, 5 do same = same and cam[i] == s.new[i] end
			if same then ffi.copy(cam, s.old, 24) end -- иначе камеру уже переставила игра или сервер
			if s.near and floats(s.rw + RW_NEAR)[0] == s.nearNew then setNear(ptr(s.rw), s.near) end
		end

		local function apply()
			local ped, active = S.ped, u8(CAMERA + 0x59)
			if ped == 0 or active > 2 then fp.base = nil return end
			local cam = CAMERA + CAMS + active*CAM_SIZE
			local mode, target, vehicle = u16(cam + CAM_MODE), u32(cam + CAM_TARGET), u32(ped + PED_VEHICLE)
			if not (FOOT_MODES[mode] or CAR_MODES[mode]) or target ~= ped and (target == 0 or target ~= vehicle) then
				fp.base = nil
				return
			end
			local inCar = vehicle ~= 0 and bit.band(u8(ped + PED_FLAGS), 1) ~= 0
			local base = inCar and vehicle or ped
			local pm, bm = u32(ped + PLACE_MATRIX), u32(base + PLACE_MATRIX)
			if pm == 0 or bm == 0 then fp.base = nil return end
			bm = floats(bm)
			if fp.base ~= base then
				-- Сели или вышли: продолжаем из той же точки, дальше её уточнит hideHead
				local h = fp.base and fp.head
				fp.head = nil
				local l = h and toLocal(bm, h[1], h[2], h[3])
				if not l or l[1]*l[1] + l[2]*l[2] + l[3]*l[3] > 9 then
					l = toLocal(bm, toWorld(floats(pm), {0, 0.05, 0.65}))
				end
				fp.base, fp.eye = base, l
			end

			local m = floats(CAMERA + CAMERA_MATRIX)
			local look = floats(cam + CAM_FRONT)
			local front, up = { look[0], look[1], look[2] }, nil
			if inCar and CAR_MODES[mode] then
				local yaw, pitch = S.yaw, S.pitch
				if u8(cam + CAM_LOOK) ~= 0 then yaw, pitch = math.pi, 0
				elseif u8(cam + CAM_LOOK + 1) ~= 0 then yaw, pitch = math.pi/2, 0
				elseif u8(cam + CAM_LOOK + 2) ~= 0 then yaw, pitch = -math.pi/2, 0 end
				front, up = carView(bm, yaw, pitch)
			end

			-- Смещение вперёд - по взгляду, а не по корпусу: иначе, обернувшись, видно себя изнутри
			local x, y, z = toWorld(bm, fp.eye)
			fp.head = { x, y, z }
			local flat = math.sqrt(front[1]*front[1] + front[2]*front[2])
			if flat > 0.01 then
				x, y = x + front[1]/flat*S.forward, y + front[2]/flat*S.forward
			end
			z = z + S.up
			if x ~= x or y ~= y or z ~= z then fp.base = nil return end

			local rw = u32(CAMERA + CAMERA_RW)
			if rw == 0 then return end
			local s = { cam = cam + CAM_FRONT, rw = rw, old = ffi.new("float[6]"), new = ffi.new("float[6]") }
			ffi.copy(s.old, look, 24)
			look[0], look[1], look[2], look[3], look[4], look[5] = front[1], front[2], front[3], x, y, z
			ffi.copy(s.new, look, 24)
			fp.saved = s
			if up then
				-- Как в CCamera::Process: "вправо" у камеры - Up x Front
				m[0] = up[2]*front[3] - up[3]*front[2]
				m[1] = up[3]*front[1] - up[1]*front[3]
				m[2] = up[1]*front[2] - up[2]*front[1]
				for i = 0, 2 do m[4+i], m[8+i] = front[i+1], up[i+1] end
			end
			m[12], m[13], m[14] = x, y, z
			-- У игры есть и вторая копия - матрица самого объекта камеры
			local place = u32(CAMERA + PLACE_MATRIX)
			if place ~= 0 and place ~= CAMERA + CAMERA_MATRIX then
				local p = floats(place)
				for i = 0, 2 do p[i], p[4+i], p[8+i], p[12+i] = m[i], m[4+i], m[8+i], m[12+i] end
			end
			local near = floats(rw + RW_NEAR)[0]
			if near > NEAR then
				setNear(ptr(rw), NEAR)
				s.near, s.nearNew = near, floats(rw + RW_NEAR)[0]
			end
			calcDerived(ptr(CAMERA), false, true)
			copyToRw(ptr(CAMERA), false)
		end

		-- После PreRender кости уже стоят: запоминаем, где голова, и стягиваем её (вместе с аксессуарами) в точку
		local head = ffi.new("float[3]")
		local function hideHead()
			if not fp.saved or S.ped == 0 then return end
			getBonePosition(ptr(S.ped), head, 5, true)
			local bm = u32(fp.base + PLACE_MATRIX)
			if bm == 0 then return end
			local l, eye = toLocal(floats(bm), head[0], head[1], head[2]), fp.eye
			if l[1]*l[1] + l[2]*l[2] + l[3]*l[3] < 9 then -- NaN тоже не пройдёт
				-- Плавно: при беге голова качается и ныряет вперёд
				local k = 1 - math.exp(-floats(0xB7CB5C)[0]/50*8)
				for i = 1, 3 do eye[i] = eye[i] + (l[i] - eye[i])*k end
			end
			local clump = u32(S.ped + 0x18)
			local hier = clump ~= 0 and getHierarchy(ptr(clump)) or nil
			if hier == nil then return end
			local matrices = u32(tonumber(ffi.cast("uintptr_t", hier)) + 8)
			if matrices == 0 then return end
			for bone = 5, 8 do -- голова, брови, челюсть; шея остаётся, иначе пропадёт воротник
				local i = getBoneIndex(hier, bone)
				if i >= 0 then
					local b = floats(matrices + i*0x40)
					for axis = 0, 8, 4 do b[axis], b[axis+1], b[axis+2] = 0, 0, 0 end
				end
			end
		end

		local function guarded(f)
			local ok, err = pcall(f)
			if not ok then ffi.copy(S.error, tostring(err):sub(1, 255)) end -- в журнал напишет tick
		end

		local process = ffi.cast("void(__thiscall*)(void*)", S.process)
		local preRender = ffi.cast("void(__cdecl*)()", S.preRender)
		local function address(callback)
			return tonumber(ffi.cast("uintptr_t", callback))
		end
		S.onProcess = address(ffi.cast("void(__thiscall*)(void*)", function(camera)
			guarded(restore)
			process(camera)
			guarded(apply)
		end))
		S.onPreRender = address(ffi.cast("void(__cdecl*)()", function()
			preRender()
			guarded(hideHead)
		end))
		S.restore = address(ffi.cast("void(__cdecl*)()", function() guarded(restore) end))
	end

	local HOOK_SIG = 0x50465342
	local u8, u32 = memory.getuint8, memory.getuint32

	-- Вызов игры ведём через переходник "jmp [ячейка]". При выгрузке скрипта в ячейку возвращаем игру, а сам
	-- переходник остаётся: на него мог встать чужой хук. Перед кодом: метка, исходный адрес, ячейка
	local function hook(site)
		if u8(site) ~= 0xE8 then return nil end
		local target = (site + 5 + u32(site + 1)) % 0x100000000
		local base = target - 12
		if not isMemoryOk(base, 12) or u32(base) ~= HOOK_SIG then
			local mem = ffi.C.VirtualAlloc(nil, 4096, MEM_COMMIT + MEM_RESERVE, 0x40)
			if mem == nil then return nil end
			base = tonumber(ffi.cast("uintptr_t", mem))
			memory.setuint32(base, HOOK_SIG)
			memory.setuint32(base + 4, target)
			memory.setuint32(base + 8, target)
			memory.setuint8(base + 12, 0xFF) -- jmp dword [base + 8]
			memory.setuint8(base + 13, 0x25)
			memory.setuint32(base + 14, base + 8)
			memory.setuint32(site + 1, (base + 12 - site - 5) % 0x100000000, true)
		end
		return base
	end

	-- Ставим при первом включении: кто видом не пользуется, у того игра не тронута
	local function install()
		if fp.installed ~= nil then return fp.installed end
		fp.installed = false
		if u32(0x53C0FE) ~= 0xB6F028 then return false end -- mov ecx, TheCamera в CGame::Process
		local process, preRender = hook(0x53C104), hook(0x53E9FE) -- CCamera::Process, CRenderer::PreRender
		if not process or not preRender then return false end
		S.process, S.preRender = u32(process + 4), u32(preRender + 4)

		local lua = ffi.load("lua51")
		local L = lua.sfrp_newstate()
		if L == nil then return false end
		lua.sfrp_openlibs(L)
		local code = string.dump(native)
		local failed = lua.sfrp_loadbuffer(L, code, #code, "=first person") ~= 0
		if not failed then
			lua.sfrp_pushnumber(L, tonumber(ffi.cast("uintptr_t", ffi.cast("void*", S))))
			lua.sfrp_pushstring(L, SHARED)
			failed = lua.sfrp_pcall(L, 2, 0, 0) ~= 0
		end
		if failed then
			local err = lua.sfrp_tolstring(L, -1, nil)
			log("first person: %s", err ~= nil and ffi.string(err) or "?")
			lua.sfrp_close(L)
			return false
		end
		fp.lua, fp.state = lua, L
		fp.hooks = {
			{ cell = process + 8, original = S.process, callback = S.onProcess },
			{ cell = preRender + 8, original = S.preRender, callback = S.onPreRender },
		}
		fp.installed = true
		return true
	end

	-- Пока вид выключен, игра наш код не вызывает
	local function attach(on)
		if not fp.state or fp.attached == on then return end
		fp.attached = on
		for _, h in ipairs(fp.hooks) do memory.setuint32(h.cell, on and h.callback or h.original) end
		if not on then ffi.cast("void(__cdecl*)()", S.restore)() end
	end

	function fp.remove()
		S.ped = 0
		attach(false)
		if fp.state then
			fp.lua.sfrp_close(fp.state)
			fp.state, fp.installed = nil, false
		end
	end

	-- Первое лицо - ещё один шаг в круге камер GTA. Следим за дальностью, а не за клавишей: работает и с
	-- переназначенной V. Игра на V уменьшает номер: пешком 3 (далеко), 2, 1, снова 3; в машине 3, 2, 1,
	-- 0 (бампер), 5 (кинокамера), 3. Наш шаг - пешком после 1, в машине после бампера; под ним стоит 3
	local function cycle(inCar)
		local address = inCar and 0xB6F0DC or 0xB6F0F0 -- TheCamera: дальность в машине и пешком
		local zoom, last = memory.getuint32(address), fp.zoomAt == address and fp.zoom or nil
		if fp.on then
			if not last then
				memory.setuint32(address, 3) -- сели, вышли или вернулись к виду
			elseif zoom ~= 3 then
				fp.on = false
				memory.setuint32(address, inCar and 5 or 3)
			end
		elseif inCar and zoom == 5 and (last == 0 or last == 1) or not inCar and zoom == 3 and last == 1 then
			fp.on = true
			memory.setuint32(address, 3)
		end
		fp.zoomAt, fp.zoom = address, memory.getuint32(address)
	end

	-- Каждый кадр до расчёта камеры. enabled - мы на сервере с поддержкой
	function fp.tick(now, enabled)
		S.ped = 0
		if S.error[0] ~= 0 and fp.attached then
			log("first person: %s", ffi.string(S.error))
			SS.notify("Вид от первого лица отключён из-за ошибки.")
			S.error[0], fp.on = 0, false
		end
		if cfg.fp_view == 0 then fp.on = false end
		if not enabled or cfg.fp_view == 0 or SS.cam or not doesCharExist(PLAYER_PED) or isCharDead(PLAYER_PED) then
			fp.zoomAt = nil
			attach(false)
			return
		end
		local inCar = isCharInAnyCar(PLAYER_PED)
		cycle(inCar)
		if not fp.on then
			attach(false)
			return
		end
		if not install() then
			fp.on = false
			setConfig("fp_view", 0)
			SS.notify("Вид от первого лица недоступен в этой сборке игры.")
			return
		end
		S.ped, S.yaw, S.pitch = getCharPointer(PLAYER_PED), fp.yaw, fp.pitch
		S.forward, S.up = cfg.fp_forward/100, cfg.fp_up/100
		attach(true)

		-- В машине осматриваемся мышью сами: камера игры в это время летит за машиной
		if not inCar then
			fp.yaw, fp.pitch = 0, 0
			return
		end
		local dx, dy = 0, 0
		local flying = isCharInAnyHeli(PLAYER_PED) or isCharInAnyPlane(PLAYER_PED)
		local mouseSteers = u8(flying and 0xC1CC03 or 0xC1CC02) ~= 0
		if not mouseSteers and not sampIsCursorActive() and not SS.menus() and not SS.edit then
			dx, dy = getPcMouseMovement()
		end
		if dx ~= 0 or dy ~= 0 then
			local k = memory.getfloat(0xB6EC1C)*1.75 -- чувствительность мыши из настроек игры
			fp.lookAt = now
			fp.yaw = math.max(-2.6, math.min(2.6, fp.yaw - dx*k))
			fp.pitch = math.max(-0.7, math.min(0.9, fp.pitch - dy*k))
		elseif now - fp.lookAt > 1.5 and getCarSpeed(storeCarCharIsInNoSave(PLAYER_PED)) > 2 then
			local k = math.exp(-memory.getfloat(0xB7CB5C)/50*3) -- поехали - взгляд возвращается на дорогу
			fp.yaw, fp.pitch = fp.yaw*k, fp.pitch*k
		end
		S.yaw, S.pitch = fp.yaw, fp.pitch
	end
end

do
	local imgui                     -- mimgui; nil - меню нет
	local menuFont
	-- Буферы виджетов, общие для всех полей: значение из cfg кладём прямо перед виджетом
	local boolBuf, intBuf, floatBuf, colorBuf

	local function u8(s)
		return (s:gsub("[\128-\255]", function(c)
			local b = c:byte()
			if b == 0x97 then return "\226\128\148" end -- —
			if b == 0xB9 then return "\226\132\150" end -- №
			local code = b >= 0xC0 and b - 0xC0 + 0x410 or b == 0xA8 and 0x401 or b == 0xB8 and 0x451 or nil
			if not code then
				return "?"
			end
			return string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64)
		end))
	end
	assert(u8("\192\255\168\184") == "\208\144\209\143\208\129\209\145") -- АяЁё

	-- Один стиль для меню, FastSS, всплывающих подсказок и редактора цветов.
	local function applyMenuStyle()
		local style, v = imgui.GetStyle(), imgui.ImVec2
		style.WindowPadding, style.FramePadding = v(20,20), v(12,8)
		style.ItemSpacing, style.ItemInnerSpacing = v(8,8), v(8,4)
		style.WindowRounding, style.ChildRounding, style.PopupRounding = 16, 12, 12
		style.FrameRounding, style.TabRounding, style.GrabRounding = 9, 6, 4
		style.WindowBorderSize, style.ChildBorderSize, style.PopupBorderSize = 1, 1, 1
		style.FrameBorderSize, style.GrabMinSize, style.IndentSpacing = 1, 12, 16
		style.ScrollbarSize, style.ScrollbarRounding = 12, 6
		style.ButtonTextAlign = v(0.5,0.5)

		local function color(rgb, alpha)
			return imgui.ImVec4(bit.rshift(rgb,16)/255, bit.band(bit.rshift(rgb,8),255)/255, bit.band(rgb,255)/255, alpha or 1)
		end
		local c = {}
		for name, rgb in pairs(UI) do
			if type(rgb) == "number" then c[name] = color(rgb) end
		end
		UI.colors = c
		c.clear, c.scrim = color(UI.bg,0), color(UI.bg,0.92)
		c.tint, c.selected = color(UI.accent,0.14), color(UI.accent,0.24)
		-- mimgui 1.7: строки списков и пресетов используют Header и Separator.
		local roles = {
			Text = c.text, TextDisabled = c.muted, WindowBg = c.scrim, ChildBg = c.panel,
			PopupBg = c.panel, Border = c.line, BorderShadow = c.clear,
			FrameBg = c.field, FrameBgHovered = c.raised, FrameBgActive = c.strong,
			TitleBg = c.panel, TitleBgActive = c.raised, TitleBgCollapsed = c.panel, MenuBarBg = c.panel,
			ScrollbarBg = c.bg, ScrollbarGrab = c.strong, ScrollbarGrabHovered = c.faint, ScrollbarGrabActive = c.muted,
			CheckMark = c.accent, SliderGrab = c.accent, SliderGrabActive = c.hover,
			Button = c.field, ButtonHovered = c.line, ButtonActive = c.strong,
			Header = c.panel, HeaderHovered = c.tint, HeaderActive = c.selected,
			Separator = c.line, SeparatorHovered = c.hover, SeparatorActive = c.accent,
			ResizeGrip = c.strong, ResizeGripHovered = c.hover, ResizeGripActive = c.accent,
			Tab = c.panel, TabHovered = c.tint, TabActive = c.raised,
			TabUnfocused = c.panel, TabUnfocusedActive = c.raised,
			PlotLines = c.muted, PlotLinesHovered = c.text, PlotHistogram = c.accent, PlotHistogramHovered = c.hover,
			TextSelectedBg = c.selected, DragDropTarget = c.accent, NavHighlight = c.accent,
			NavWindowingHighlight = c.text, NavWindowingDimBg = c.scrim, ModalWindowDimBg = color(UI.bg,0.6),
		}
		for role, value in pairs(roles) do style.Colors[imgui.Col[role]] = value end
		local pack = imgui.GetColorU32Vec4
		UI.packedAccent = pack(c.accent)
		SS.paint = {
			panel = pack(c.panel), text = pack(c.text), accent = UI.packedAccent,
			shade = pack(color(UI.bg,0.6)), grid = pack(color(UI.text,0.45)),
			success = pack(c.success), failure = pack(c.danger),
		}

		local io = imgui.GetIO()
		-- В стандартном наборе Cyrillic нет длинного тире и знака номера.
		local fonts, builder = io.Fonts, imgui.ImFontGlyphRangesBuilder()
		builder:AddRanges(fonts:GetGlyphRangesCyrillic())
		builder:AddText("\226\128\147\226\128\148\226\128\166\226\132\150") -- – — … №
		UI.glyphs = imgui.ImVector_ImWchar()
		builder:BuildRanges(UI.glyphs)
		local ranges = UI.glyphs[0].Data
		local function manrope(name, size)
			local path = UI.fontDir .. name
			if not UI.verified(path, name) then return end
			local font = fonts:AddFontFromFileTTF(path, size, nil, ranges)
			if font ~= nil then return font end
		end
		local body = manrope("Manrope-Medium.ttf",18)
		if body then io.FontDefault = body end
		menuFont = manrope("Manrope-Bold.ttf",24) or fonts:AddFontFromFileTTF(getFolderPath(0x14) .. "\\trebucbd.ttf",24,nil,ranges)
		UI.sectionFont = manrope("Manrope-Bold.ttf",18) or fonts:AddFontFromFileTTF(getFolderPath(0x14) .. "\\trebucbd.ttf",18,nil,ranges)
		UI.buttons = {
			primary = {c.text, c.primaryHover, c.body, c.bg},
			accent = {c.accent, c.hover, c.press, c.bg},
			remove = {c.field, c.danger, c.dangerHover, c.text},
			busy = {c.panel, c.panel, c.panel, c.muted},
		}
	end

	function UI.button(label, kind, width)
		local colors = UI.buttons[kind]
		if colors then
			imgui.PushStyleColor(imgui.Col.Button, colors[1])
			imgui.PushStyleColor(imgui.Col.ButtonHovered, colors[2])
			imgui.PushStyleColor(imgui.Col.ButtonActive, colors[3])
			imgui.PushStyleColor(imgui.Col.Text, colors[4])
		end
		imgui.PushFont(UI.sectionFont)
		imgui.PushStyleVarFloat(imgui.StyleVar.FrameBorderSize,colors and 0 or 1)
		local clicked = imgui.Button(u8(label), imgui.ImVec2(width or 0,36))
		imgui.PopStyleVar()
		imgui.PopFont()
		if colors then imgui.PopStyleColor(4) end
		return clicked and kind ~= "busy"
	end

	function UI.section(label, flags)
		imgui.PushFont(UI.sectionFont)
		imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(4,4))
		local open = imgui.CollapsingHeader(u8(label), flags)
		imgui.PopStyleVar()
		imgui.PopFont()
		return open
	end

	function UI.tab(label)
		if not imgui.BeginTabItem(u8(label)) then return false end
		local a, b = imgui.GetItemRectMin(), imgui.GetItemRectMax()
		imgui.GetWindowDrawList():AddRectFilled(imgui.ImVec2(a.x,b.y-2), b, UI.packedAccent)
		return true
	end

	function UI.window(id, open, width, title, accent, subtitle)
		local sw, sh = getScreenResolution()
		local v = imgui.ImVec2
		width = math.min(width,sw-32)
		-- При смене вкладки или раскрытии секции окно может вырасти до высоты экрана.
		if UI.reposition and UI.reposition.id == id then
			imgui.SetNextWindowPos(UI.reposition.pos)
			UI.reposition = nil
		else
			imgui.SetNextWindowPos(v(sw/2,sh/2), imgui.Cond.FirstUseEver, v(0.5,0.5))
		end
		imgui.SetNextWindowSizeConstraints(v(width,0),v(width,sh-32))
		local flags = imgui.WindowFlags.AlwaysAutoResize + imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.NoCollapse
		-- Для SS.tick: сам он ImGui не трогает - вне кадра (до первого открытия меню) это падение
		UI.wantText = imgui.GetIO().WantTextInput
		if not imgui.Begin(id,open,flags) then return false end
		local pos, size = imgui.GetWindowPos(), imgui.GetWindowSize()
		local x = math.max(16,math.min(pos.x,sw-size.x-16))
		local y = math.max(16,math.min(pos.y,sh-size.y-16))
		if x ~= pos.x or y ~= pos.y then UI.reposition = {id=id,pos=v(x,y)} end
		imgui.BeginGroup()
		imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing,v(4,4))
		imgui.PushFont(menuFont)
		imgui.TextUnformatted(title)
		imgui.SameLine(0,0)
		imgui.TextColored(UI.colors.accent,"%s",accent)
		imgui.PopFont()
		imgui.TextDisabled("%s",subtitle)
		imgui.PopStyleVar()
		imgui.EndGroup()
		imgui.SameLine(imgui.GetWindowContentRegionMax().x-36)
		if UI.button("##close",nil,36) then open[0] = false end
		local p, dl = imgui.GetItemRectMin(), imgui.GetWindowDrawList()
		local ink = imgui.GetColorU32(imgui.IsItemHovered() and imgui.Col.Text or imgui.Col.TextDisabled)
		dl:AddLine(v(p.x+13,p.y+13),v(p.x+23,p.y+23),ink,2)
		dl:AddLine(v(p.x+23,p.y+13),v(p.x+13,p.y+23),ink,2)
		imgui.Separator()
		return true
	end

	-- Не передаём подписи из манифеста как формат printf. Длинные строки переносим.
	function UI.wrap(text, muted)
		imgui.PushStyleColor(imgui.Col.Text, muted and UI.colors.muted or UI.colors.body)
		imgui.PushTextWrapPos(0)
		imgui.TextUnformatted(text)
		imgui.PopTextWrapPos()
		imgui.PopStyleColor()
	end

	function UI.choice(label, active, radio)
		local c = UI.colors
		imgui.PushStyleVarFloat(imgui.StyleVar.FrameBorderSize,0)
		imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(4,(18-imgui.GetFontSize())/2))
		imgui.PushStyleVarFloat(imgui.StyleVar.FrameRounding,4)
		imgui.PushStyleColor(imgui.Col.FrameBg,active and c.accent or c.strong)
		imgui.PushStyleColor(imgui.Col.FrameBgHovered,active and c.hover or c.off)
		imgui.PushStyleColor(imgui.Col.FrameBgActive,active and c.press or c.faint)
		imgui.PushStyleColor(imgui.Col.CheckMark,active and c.bg or c.accent)
		boolBuf[0] = active
		local changed
		if radio then
			changed = imgui.RadioButtonBool(label,active)
		else
			changed = imgui.Checkbox(label,boolBuf)
		end
		imgui.PopStyleColor(4)
		imgui.PopStyleVar(3)
		return changed, boolBuf[0]
	end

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
		return UI.choice(u8(label),value)
	end

	local function configCheckbox(label, key)
		local changed, on = checkbox(label, cfg[key] == 1)
		if changed then
			setConfig(key, on and 1 or 0)
		end
		return changed, on
	end

	-- Строка "действие - клавиша": нажать кнопку, затем клавишу. Ввод ловит SS.waitKey
	function UI.key(label, name)
		local waiting = SS.bind == name
		imgui.AlignTextToFramePadding()
		imgui.TextUnformatted(u8(label))
		imgui.SameLine(240)
		if UI.button((waiting and "Нажмите клавишу..." or SS.keyName(name)) .. "##key_" .. name, waiting and "accent" or nil, -1) then
			SS.bind = not waiting and name or nil
		end
	end

	-- Значение рядом с ползунком, чтобы оранжевый бегунок не закрывал цифры.
	local function configSlider(label, key, format, max)
		local spec = CONFIG[key]
		local buf = spec[4] and floatBuf or intBuf
		local slider = spec[4] and imgui.SliderFloat or imgui.SliderInt
		buf[0] = cfg[key]
		imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(12,4))
		local caption = u8(label)
		if imgui.CalcTextSize(caption).x <= 152 then
			imgui.AlignTextToFramePadding()
			imgui.TextUnformatted(caption)
			imgui.SameLine(180)
		else
			UI.wrap(caption)
		end
		-- Сохраняем точность ползунка и ввод по Ctrl+клику.
		local editing = UI.activeSlider == key and imgui.GetIO().WantTextInput
		if not editing then imgui.PushStyleColor(imgui.Col.Text,UI.colors.clear) end
		imgui.SetNextItemWidth(-64)
		if slider("##" .. key,buf,spec[2],max or spec[3],spec[4] and "%.1f" or "%d") then
			setConfig(key,buf[0])
		end
		if imgui.IsItemActive() then UI.activeSlider = key end
		if not editing then imgui.PopStyleColor() end
		local right = imgui.GetWindowContentRegionMax().x
		if UI.editNumber == key then
			-- Клик по числу открывает поле: Enter или клик мимо - применить, Esc - отменить.
			local typed = spec[4] and UI.typedFloat or UI.typedInt
			imgui.SameLine(right-56)
			imgui.SetNextItemWidth(56)
			imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(6,4))
			if not UI.editStarted then imgui.SetKeyboardFocusHere() end
			if spec[4] then imgui.InputFloat("##type_" .. key,typed,0,0,"%.1f",imgui.InputTextFlags.AutoSelectAll)
			else imgui.InputInt("##type_" .. key,typed,0,0,imgui.InputTextFlags.AutoSelectAll) end
			imgui.PopStyleVar()
			if imgui.IsItemActive() then
				UI.editStarted = true
			elseif UI.editStarted then
				if typed[0] == typed[0] and typed[0] ~= UI.editFrom then
					setConfig(key,math.min(typed[0],max or spec[3]))
				end
				UI.editNumber = nil
			end
		else
			local value = u8(string.format(format or "%d",cfg[key]))
			imgui.SameLine(right-imgui.CalcTextSize(value).x)
			imgui.TextColored(UI.numberHover == key and UI.colors.accent or UI.colors.soft,"%s",value)
			if imgui.IsItemHovered() then
				UI.numberHover = key
				imgui.SetTooltip("%s",u8("Нажмите, чтобы ввести число"))
			elseif UI.numberHover == key then
				UI.numberHover = nil
			end
			if imgui.IsItemClicked() then
				local typed = spec[4] and UI.typedFloat or UI.typedInt
				typed[0] = cfg[key]
				UI.editNumber, UI.editStarted, UI.editFrom = key, false, typed[0]
			end
		end
		imgui.PopStyleVar()
	end

	local function configColor(label, key)
		local c = cfg[key]
		colorBuf[0] = math.floor(c / 0x10000) / 255
		colorBuf[1] = math.floor(c / 0x100) % 0x100 / 255
		colorBuf[2] = c % 0x100 / 255
		imgui.PushStyleVarVec2(imgui.StyleVar.FramePadding,imgui.ImVec2(12,4))
		imgui.SetNextItemWidth(imgui.GetFrameHeight())
		if imgui.ColorEdit3(u8(label), colorBuf, imgui.ColorEditFlags.NoInputs) then
			local function byte(f)
				return math.floor(math.min(math.max(f, 0), 1) * 255 + 0.5)
			end
			setConfig(key, byte(colorBuf[0]) * 0x10000 + byte(colorBuf[1]) * 0x100 + byte(colorBuf[2]))
		end
		imgui.PopStyleVar()
	end

	-- Drag from the initial rectangle so clamping at an edge never shifts the opposite corner.
	function SS.dragFrame(sw, sh)
		local mouse = imgui.GetIO().MousePos
		local mx, my = mouse.x, mouse.y
		if not imgui.IsMouseDown(0) then
			if SS.drag then SS.drag = nil; saveConfig() end
			return
		end
		if imgui.IsMouseClicked(0) then
			local x,y,w,h = SS.bounds(sw,sh)
			local function edge(p,a,b)
				if math.abs(p-a) <= 14 then return -1 end
				if math.abs(p-b) <= 14 then return 1 end
				return 0
			end
			local ex, ey = edge(mx,x,x+w), edge(my,y,y+h)
			if mx >= x-14 and mx <= x+w+14 and my >= y-14 and my <= y+h+14 then
				SS.drag = {mx=mx, my=my, x=x, y=y, w=w, h=h, ex=ex, ey=ey}
			end
		end
		local d = SS.drag
		if not d then return end
		local function adjust(pos, size, delta, edge, limit)
			if edge == -1 then
				local a = math.max(0, math.min(pos+size-100, pos+delta))
				return a, pos+size-a
			elseif edge == 1 then
				return pos, math.max(100, math.min(limit-pos, size+delta))
			end
			if d.ex ~= 0 or d.ey ~= 0 then return pos, size end
			return math.max(0, math.min(limit-size, pos+delta)), size
		end
		local x,w = adjust(d.x,d.w,mx-d.mx,d.ex,sw)
		local y,h = adjust(d.y,d.h,my-d.my,d.ey,sh)
		setConfig("ss_frame_x",x)
		setConfig("ss_frame_y",y)
		setConfig("ss_width",w)
		setConfig("ss_height",h)
	end

	-- Draw from SA-MP or the active _chat.asi room without changing either history.
	function SS.overlay()
		local sw, sh = getScreenResolution()
		local v, dl = imgui.ImVec2, imgui.GetBackgroundDrawList()
		local ink = SS.paint
		local function drawNotice()
			if not SS.notice or SS.pending then return end
			local label = u8(SS.notice)
			local size = imgui.CalcTextSize(label)
			local px, py = math.max(8,sw-size.x-48), sh-40-size.y
			dl:AddRectFilled(v(px,py),v(sw-16,sh-16),ink.panel,9)
			dl:AddRectFilled(v(px+8,py),v(sw-24,py+2),SS.success and ink.success or ink.failure)
			dl:AddText(v(px+16,py+12),ink.text,label)
		end
		if not SS.frame and not SS.pending then return drawNotice() end
		if SS.edit then SS.dragFrame(sw,sh) end
		local fx,fy,w,h = SS.bounds(sw,sh)
		local x = math.max(0, math.min(w-80, cfg.ss_left+cfg.ss_x))
		local asi, oldest, base = SS.asiHistory()
		local font = base and SS.asiFont(base)
		if not font then
			local style = SS.nativeStyle(sw)
			if not style.texture then SS.native = SS.makeFont(style,imgui) end
			font = SS.native
			if not font or not font.texture then
				SS.reset()
				SS.notify("FastSS Не удалось загрузить шрифт чата.")
				return
			end
		end
		local scale = cfg.ss_custom_font == 1 and cfg.ss_font/font.size or 1
		local function layout()
			local step = font.step*scale
			SS.lineHeight = math.ceil(step)
			local y = math.max(0, math.min(h-SS.lineHeight, cfg.ss_top+cfg.ss_y))
			return y, math.min(cfg.ss_lines, math.floor((h-y+0.0001)/step))
		end
		local y, rows = layout()
		local lines, width = {}, w-x-3
		local entries = SS.messages(asi or sampGetChatString, oldest or 0, asi ~= nil)
		for i = 99-SS.scroll, oldest or 0, -1 do
			local e = entries[i]
			if e then
				local group = e.group
				if SS.visible(group, asi ~= nil) and not (group.text:find("[SFRP]{EBEBEB} FastSS ",1,true) == 1)
					and not (SS.messagePrefix and group.text:find(SS.messagePrefix,1,true) == 1) then
					local codes, colors, advances, longest = SS.glyphs(font, asi and 65001 or 1251, e.text,
						e.prefix ~= "" and e.prefix .. " " or "", e.color, e.nick)
					-- Previous lines fit without wrapping until we hit the minimum.
					if cfg.ss_fit == 1 then
						scale = SS.fitScale(scale,font.size,width,longest)
						y, rows = layout()
					end
					local wrapped = SS.wrap(codes,colors,advances,width/scale+0.0001)
					for j = #wrapped, 1, -1 do
						lines[#lines+1] = wrapped[j]
						if #lines >= rows then break end
					end
					if #lines >= rows then break end
				end
			end
		end
		dl:PushClipRect(v(fx,fy), v(fx+w,fy+h))
		SS.drawChat(dl,v,font,lines,fx+x,fy+y,scale)
		dl:PopClipRect()
		if SS.pending then SS.ready = true; return end

		local right, bottom = fx+w, fy+h
		dl:AddRectFilled(v(0,0),v(sw,fy),ink.shade)
		dl:AddRectFilled(v(0,bottom),v(sw,sh),ink.shade)
		dl:AddRectFilled(v(0,fy),v(fx,bottom),ink.shade)
		dl:AddRectFilled(v(right,fy),v(sw,bottom),ink.shade)
		dl:AddRect(v(fx,fy),v(right-1,bottom-1),ink.accent)
		if cfg.ss_grid == 1 then
			for i = 1, 2 do
				dl:AddLine(v(fx+i*w/3,fy),v(fx+i*w/3,bottom),ink.grid)
				dl:AddLine(v(fx,fy+i*h/3),v(right,fy+i*h/3),ink.grid)
			end
		end
		if SS.edit then
			for _,cx in ipairs({fx,right}) do
				for _,cy in ipairs({fy,bottom}) do
					dl:AddRectFilled(v(cx-9,cy-9),v(cx+9,cy+9),ink.accent,4)
				end
			end
		end
		local size = string.format("%dx%d %s",w,h,cfg.ss_png == 1 and "PNG" or "JPEG")
		local hint = "Alt + ЛКМ — сдвиг и размер"
		for _, k in ipairs({{"shot", "Сохранить"}, {"menu", "Меню"}, {"frame", "Выход"}}) do
			if cfg["key_" .. k[1]] ~= 0 then hint = hint .. "    " .. SS.keyName(k[1]) .. " " .. k[2] end
		end
		hint = u8(hint)
		local offset = imgui.CalcTextSize(size).x+16
		local folder = u8("Снимки сохраняются в " .. SS.dir)
		local width = math.max(offset+imgui.CalcTextSize(hint).x, imgui.CalcTextSize(folder).x)+32
		local hx = math.max(8,math.min(fx,sw-width-8))
		local hy = bottom+70 <= sh and bottom+8 or fy >= 70 and fy-66 or sh-66
		if SS.notice and hy+58 > sh-64 and hx+width > sw-imgui.CalcTextSize(u8(SS.notice)).x-56 then hy = sh-122 end
		dl:AddRectFilled(v(hx,hy),v(hx+width,hy+58),ink.panel,9)
		dl:AddText(v(hx+16,hy+9),ink.accent,size)
		dl:AddText(v(hx+16+offset,hy+9),ink.text,hint)
		dl:AddText(v(hx+16,hy+31),ink.text,folder)
		drawNotice()
	end

	function SS.settings()
		local sw, sh = getScreenResolution()
		local x,y,w,h = SS.bounds(sw,sh)
		if UI.window("##FastSS", SS.open, 600, "Fast", "SS",
			string.format("%dx%d   X %d   Y %d   |   %s",w,h,x,y,cfg.ss_png == 1 and "PNG" or "JPEG")) then
			local column = math.floor((imgui.GetContentRegionAvail().x-16)/3)
			if UI.button(SS.frame and "К рамке" or SS.keyLabel("Рамка", "frame"), "accent", column) then
				if not SS.frame then SS.toggleFrame() end
				SS.open[0] = false
			end
			imgui.SameLine()
			if UI.button(SS.keyLabel("Сохранить", "shot"), "primary", column) then SS.shoot() end
			imgui.SameLine()
			if UI.button(SS.cam and "Выключить CamHunt" or SS.keyLabel("CamHunt", "cam"), nil, -1) then SS.camera(not SS.cam) end
			UI.wrap(u8("Alt + ЛКМ — переместить рамку. Потяните за угол, чтобы изменить размер."), true)
			UI.wrap(u8("Снимки сохраняются в " .. SS.dir), true)
			imgui.Separator()
			local function slider(label, key, max)
				configSlider(label,key,nil,max)
			end
			local presetWidth = math.floor((imgui.GetContentRegionAvail().x-24)/4)
			local function size(w,h,label)
				if UI.button(label or (w .. "x" .. h), nil, label and -1 or presetWidth) then
					setConfig("ss_width",math.min(w,sw))
					setConfig("ss_height",math.min(h,sh))
					setConfig("ss_frame_x",0)
					setConfig("ss_frame_y",0)
				end
			end
			if imgui.BeginTabBar("##ss") then
				if UI.tab("Кадр") then
					size(800,700); imgui.SameLine(); size(1000,700); imgui.SameLine(); size(1280,720)
					imgui.SameLine(); size(sw,sh,"Весь экран")
					slider("Ширина", "ss_width", sw)
					slider("Высота", "ss_height", sh)
					x,y,w,h = SS.bounds(sw,sh)
					if x ~= cfg.ss_frame_x then setConfig("ss_frame_x",x) end
					if y ~= cfg.ss_frame_y then setConfig("ss_frame_y",y) end
					if sw > w then slider("Рамка X", "ss_frame_x", sw-w) end
					if sh > h then slider("Рамка Y", "ss_frame_y", sh-h) end
					if UI.button("По центру") then
						setConfig("ss_frame_x",(sw-w)/2)
						setConfig("ss_frame_y",(sh-h)/2)
					end
					configCheckbox(SS.keyLabel("PNG вместо JPEG", "format"), "ss_png")
					if cfg.ss_png == 0 then slider("Качество JPEG", "ss_quality") end
					configCheckbox("Сетка третей", "ss_grid")
					imgui.EndTabItem()
				end
				if UI.tab("Пресеты") then
					for i = 1, 3 do
						local id = "ss" .. i .. "_"
						if UI.button("Применить " .. i, nil, column) then
							for key in pairs(SS.profile) do setConfig("ss_" .. key, cfg[id .. key]) end
						end
						imgui.SameLine()
						if UI.button("Записать " .. i, nil, column) then
							for key in pairs(SS.profile) do setConfig(id .. key, cfg["ss_" .. key]) end
						end
						imgui.SameLine()
						imgui.AlignTextToFramePadding()
						local description = string.format("%dx%d  %s",cfg[id.."width"],cfg[id.."height"],cfg[id.."png"] == 1 and "PNG" or "JPEG")
						imgui.SetCursorPosX(imgui.GetWindowContentRegionMax().x-imgui.CalcTextSize(description).x)
						imgui.TextDisabled(description)
					end
					imgui.Separator()
					imgui.EndTabItem()
				end
				if UI.tab("Чат SA-MP") then
					configCheckbox("Свой размер текста", "ss_custom_font")
					if cfg.ss_custom_font == 1 then slider("Размер текста", "ss_font") end
					slider("Отступ слева", "ss_left")
					slider("Отступ сверху", "ss_top")
					slider("Сдвиг X", "ss_x", math.min(sw,cfg.ss_width))
					slider("Сдвиг Y", "ss_y", math.min(sh,cfg.ss_height))
					slider("Шаг стрелок", "ss_step")
					slider("Строк", "ss_lines")
					if UI.button("Сбросить сдвиг (Home)") then SS.move(0,0) end
					UI.wrap(u8("Стрелки двигают чат. PgUp и PgDn листают историю."), true)
					imgui.TextUnformatted(u8("Длинные строки"))
					imgui.SameLine(180)
					if UI.button("Переносить", cfg.ss_fit == 0 and "accent" or nil) then setConfig("ss_fit",0) end
					imgui.SameLine()
					if UI.button("Уменьшать шрифт", cfg.ss_fit == 1 and "accent" or nil) then setConfig("ss_fit",1) end
					configCheckbox("РП чаты: речь, /me, /do, рация, телефон", "ss_rp")
					configCheckbox("Обычный чат игроков (Ник: текст)", "ss_players")
					configCheckbox("Сервер и клиент", "ss_server")
					configCheckbox("Показывать (( ... )) и [OOC]", "ss_ooc")
					configCheckbox("Показывать объявления и рекламу", "ss_ads")
					imgui.EndTabItem()
				end
				if UI.tab("CamHunt") then
					configCheckbox("Включать с рамкой", "ss_auto")
					slider("Скорость", "ss_speed")
					slider("Чувствительность", "ss_sensitivity")
					UI.wrap(u8(SS.keyName("cam") .. " — камера, " .. SS.keyName("lock") .. " — фиксация, мышь — обзор"))
					UI.wrap(u8("I / K — вперёд и назад, J / L — в стороны, O / U — вверх и вниз"))
					imgui.EndTabItem()
				end
				if UI.tab("Клавиши") then
					UI.key("Меню FastSS", "menu")
					UI.key("Рамка", "frame")
					UI.key("Сохранить снимок", "shot")
					UI.key("CamHunt", "cam")
					UI.key("Фиксация камеры", "lock")
					UI.key("PNG / JPEG", "format")
					UI.wrap(u8("Нажмите на кнопку, затем на клавишу. Backspace — убрать клавишу, повторное нажатие на кнопку — отмена."), true)
					UI.wrap(u8("Клавиша не срабатывает? Её может перехватывать другая программа или скрипт, а на ноутбуке для F1–F12 бывает нужна Fn. Назначьте другую."), true)
					if UI.button("Вернуть стандартные", nil, -1) then
						SS.bind = nil
						for key, spec in pairs(CONFIG) do
							if key:find("^key_") then setConfig(key, spec[1]) end
						end
					end
					imgui.EndTabItem()
				end
				imgui.EndTabBar()
			end
		end
		imgui.End()
		if cfgDirtyAt then saveConfig() end
	end

	-- Изменения версий новее from (versionCode)
	local function drawChangelog(from)
		for _, e in ipairs(UI.changelog) do
			if versionCode(e[1]) > from then
				imgui.PushFont(UI.sectionFont)
				imgui.TextUnformatted(e[1])
				imgui.PopFont()
				imgui.SameLine()
				imgui.TextDisabled(e[2])
				for i = 3, #e do
					UI.wrap(u8("— " .. e[i]))
				end
			end
		end
	end

	local function drawNews()
		if UI.window("##news", UI.news, 480, "master-", "script", u8("Скрипт обновлён до версии ") .. VERSION) then
			drawChangelog(UI.newsFrom)
			UI.wrap(u8("Прошлые обновления: /bwp -> История обновлений."), true)
			if UI.button("Понятно", "primary", -1) then
				UI.news[0] = false
			end
		end
		imgui.End()
	end

	-- Окно с изменениями, один раз после обновления. false - игрок занят, спросить позже
	function UI.showNews()
		local current, seen = versionCode(VERSION), cfg.seen_version
		if seen >= current or not UI.news then
			return true
		end
		if sampIsChatInputActive() or sampIsDialogActive() or sampIsScoreboardOpen() or sampIsCursorActive() or isSampfuncsConsoleActive()
			or SS.menus() or SS.frame or SS.pending or SS.cam or isKeyDown(1) or isKeyDown(2) then
			return false                -- и не посреди стрельбы: окно забирает мышь
		end
		UI.newsFrom = seen > 0 and seen or current - 1 -- до 1.7.0 версию не запоминали: только последние изменения
		setConfig("seen_version", current)
		saveConfig()
		UI.news[0] = true
		return true
	end

	local function drawMenu()
		if not UI.window("##sfrp", menuOpen, 480, "Brentwood ", "Project", u8("Настройки, версия ") .. VERSION) then
			imgui.End()
			return
		end
		if updateVersion or updateStarted then
			local busy = updateReady or updateStarted and localClock() - updateStarted < UPDATE_TIMEOUT
			local label = busy and "Скачивание..." or "Обновить скрипт до " .. updateVersion
			if UI.button(label, busy and "busy" or "primary", -1) then
				startUpdate()
			end
		end

		if UI.button(SS.keyLabel("FastSS   Снимки и камера", "menu"), (updateVersion or updateStarted) and "accent" or "primary", -1) then
			menuOpen[0], SS.open[0] = false, true
		end
		local open = imgui.TreeNodeFlags.DefaultOpen
		if UI.section("Снег", open) then
			for mode = SNOW_OFF, SNOW_ALWAYS do
				if UI.choice(u8(SNOW_MODES[mode]), cfg.mode == mode, true) and cfg.mode ~= mode then
					setConfig("mode", mode)
				end
			end
			configSlider("Интенсивность", "density", "%d%%")
			configSlider("Размер снежинок", "snow_size", "%d%%")
		end

		if UI.section("Вид от первого лица", open) then
			configCheckbox("Первое лицо на клавише камеры (V)", "fp_view")
			hint("Пешком — после самой близкой камеры, в машине — после вида с бампера.\nВ машине осматривайтесь мышью, Q и E — по сторонам.")
			configSlider("Камера вперёд", "fp_forward", "%d см")
			configSlider("Камера вверх", "fp_up", "%d см")
		end

		if UI.section("Синхронизация", open) then
			configCheckbox("Показывать, кто печатает", "show_typing")
			hint("Значок клавиатуры у игроков, которые пишут в чат.")
			configCheckbox("Сообщать, что я печатаю", "send_typing")
			hint("Выключено — другие игроки не увидят значок у вас.")
			configCheckbox("Синхронизировать тонировку", "sync_tint")
			hint("Тонировка стёкол, которую ставят в СТО.\nВыключено — стёкла всех машин без тонировки.")
			local changed, on = configCheckbox("Синхронизировать handling", "sync_handling")
			if changed and not on then
				detachAll()
			end
			hint("Дрифт-тюнинг и клиренс, которые ставят в СТО.\nВыключено — все машины ездят и стоят как стоковые.")
		end

		if has(F_TRACERS) and UI.section("Трассера выстрелов") then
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
			if UI.button("Очистить трассера", "remove", -1) then
				tracers = {}
			end
		end

		if has(F_SKINS) and UI.section("Скины игроков") then
			UI.wrap(u8("Свои модели, которые игроки загрузили на сайте. Без них вы видите вместо таких скинов обычные скины GTA."))
			for _, mode in ipairs({ SKINS_ASK, SKINS_ALL, SKINS_NEEDED, SKINS_OFF }) do
				if UI.choice(u8(SKINS_MODES[mode]), cfg.skins_mode == mode, true) and cfg.skins_mode ~= mode then
					Skins.setMode(mode)
				end
			end
			if Skins.hasModloader() then
				imgui.TextDisabled(u8("Папка: modloader\\sfrp-skins"))
			else
				UI.wrap(u8("ModLoader не найден — скины не скачиваются. Установите его в папку игры и перезапустите её."))
			end
			UI.wrap(u8(string.format("Скачано %d из %d%s", Skins.have, Skins.total,
				Skins.total > Skins.have and string.format(", осталось %.1f МБ", Skins.missingBytes / 1048576) or "")), true)
			if Skins.downloading > 0 then
				imgui.TextDisabled(u8("Скачивание..."))
			elseif Skins.total > Skins.have and UI.button("Скачать недостающие", nil, -1) then
				Skins.downloadAll()
			end
			if Skins.have > 0 and UI.button("Очистить скачанные", "remove", -1) then
				Skins.clearCache()
			end
		end

		if has(64) and UI.section("Транспорт игроков") then
			local v = Skins.vehicles
			UI.wrap(u8("Модели с сайта для отдельных машин. Характеристики остаются от GTA. Визуальный тюнинг и покрасочные работы не показываются."))
			for _, mode in ipairs({ SKINS_ASK, SKINS_ALL, SKINS_NEEDED, SKINS_OFF }) do
				if UI.choice(u8(SKINS_MODES[mode]) .. "##vehicles", cfg.vehicles_mode == mode, true) and cfg.vehicles_mode ~= mode then
					v.setMode(mode)
				end
			end
			local have, total, missing, active, supported, version = v.stats()
			imgui.TextDisabled(u8("Папка: moonloader\\resource\\sfrp\\vehicles"))
			if not supported then
				UI.wrap(u8("Замена недоступна в этой сборке игры."))
			elseif cfg.vehicles_mode == SKINS_OFF then
				imgui.TextDisabled(u8("Показ и загрузка отключены."))
			elseif version == 0 then
				imgui.TextDisabled(u8("Ожидание списка от сервера."))
			elseif not v.listed then
				imgui.TextDisabled(u8(active and "Загрузка списка..." or "Список недоступен. Повторим автоматически."))
			end
			UI.wrap(u8(string.format("Скачано %d из %d (%.1f из %.1f МБ), осталось %.1f МБ",
				have, #v.list, (total-missing)/1048576, total/1048576, missing/1048576)), true)
			if active then
				imgui.TextDisabled(u8("Скачивание..."))
			elseif missing > 0 and UI.button("Скачать недостающие##vehicles", nil, -1) then
				v.downloadAll()
			end
			if total > missing and UI.button("Очистить кэш и отключить показ", "remove", -1) then v.clearCache() end
			for _, e in ipairs(v.list) do
				imgui.Separator()
				UI.wrap(e.label .. u8(string.format(" #%u, версия %d, GTA %d, %.2f МБ — %s",
					e.id, e.rev, e.base, (e.pc.dff.s + e.pc.txd.s)/1048576, v.status(e))))
			end
		end
		if has(Skins.maps.FEATURE) and UI.section("Маппинг игроков") then
			local maps = Skins.maps
			UI.wrap(u8("Замена моделей, текстур и коллизии карты, которую игроки загрузили на сайте."))
			if not Skins.hasModloader() then
				UI.wrap(u8("ModLoader не найден — маппинг не скачивается. Установите его в папку игры и перезапустите её."))
			else
				local changed, on = checkbox("Скачивать и показывать", cfg.maps_mode == maps.ON)
				if changed then
					maps.setMode(on and maps.ON or maps.OFF)
				end
				if #maps.list == 0 then
					imgui.TextDisabled(u8("Паков пока нет."))
				end
				for _, e in ipairs(maps.list) do
					imgui.Separator()
					local label = e.title .. "##map" .. e.id
					local long = e.title:find("##",1,true) or imgui.CalcTextSize(e.title).x > imgui.GetContentRegionAvail().x-32
					if long then label = "##map" .. e.id end
					local toggled, enabled = UI.choice(label,not maps.disabled[e.id])
					if long then
						imgui.SameLine()
						UI.wrap(e.title)
						if imgui.IsItemClicked() then toggled, enabled = true, not enabled end
					end
					if toggled then maps.setEnabled(e.id,enabled) end
					UI.wrap(u8(string.format("№ %d, ", e.id)) .. e.owner
						.. u8(string.format(", %.1f МБ, файлов %d из %d", e.bytes / 1048576, e.have, #e.pc + #e.col)), true)
				end
				if maps.downloading() then
					imgui.TextDisabled(u8("Скачивание..."))
				elseif maps.restart then
					imgui.TextDisabled(u8("Изменения видны после перезапуска игры."))
				end
				if #maps.list > 0 and not maps.downloading() and UI.button("Скачать заново", nil, -1) then
					maps.wipe()
				end
				if #maps.list > 0 and UI.button("Удалить скачанные и выключить", "remove", -1) then
					setConfig("maps_mode", maps.OFF)
					maps.wipe()
				end
			end
		end

		if UI.section("История обновлений") then
			drawChangelog(0)
		end

		if UI.section("Прочее") then
			configCheckbox("Сообщение о скрипте после входа", "join_info")
			configCheckbox("Проверять обновления", "check_updates")
			hint("Через 30 с после запуска — есть ли новая версия на GitHub.")
			if not updateVersion and not updateStarted then
				if UI.button("Проверить сейчас", nil, -1) then
					checkVersion()
				end
				if updateChecked then
					imgui.TextDisabled(u8("Установлена последняя версия."))
				end
			end
		end

		imgui.End()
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
		UI.typedInt, UI.typedFloat = imgui.new.int(0), imgui.new.float(0)
		colorBuf = imgui.new.float[3]()

		imgui.OnInitialize(applyMenuStyle)
		SS.open = imgui.new.bool(false)
		UI.news = imgui.new.bool(false)
		SS.messagePrefix = UI.prefix .. "FastSS "
		local overlay
		overlay = imgui.OnFrame(function()
			if SS.notice and localClock() >= SS.untilTime then SS.notice = nil end
			overlay.HideCursor, overlay.LockPlayer = not SS.edit, not not SS.edit
			return SS.frame or SS.pending ~= nil or SS.notice ~= nil
		end, SS.overlay)
		overlay.HideCursor = true
		imgui.OnFrame(function() return menuOpen[0] end, drawMenu)
		imgui.OnFrame(function() return SS.open[0] end, SS.settings)
		imgui.OnFrame(function() return UI.news[0] end, drawNews)
		-- Registered after mimgui so the filtered chat is already in the back buffer.
		addEventHandler("onD3DPresent", SS.present)
	end

	-- mimgui нет или он не запустился: скачиваем в moonloader/lib/mimgui. Файлы кладём, только когда
	-- проверены все, рабочий mimgui другой версии не трогаем. false - уже скачивается
	function UI.installMimgui()
		local now = localClock()
		if UI.mimguiReady or UI.mimguiAt and now - UI.mimguiAt < 60 then
			return false
		end
		UI.mimguiAt = now
		local lib = getWorkingDirectory() .. "\\lib"
		local dir = lib .. "\\mimgui\\"
		createDirectory(lib)
		createDirectory(dir)
		local url = SCRIPT_URL:gsub("sfrp%.lua$", "lib/mimgui/")
		local missing, left = {}, 0
		for name in pairs(UI.mimgui) do
			if not UI.verified(dir .. name, name) then
				missing[#missing + 1] = name
			end
		end
		left = #missing
		if left == 0 then
			UI.mimguiReady = "installed"
		end
		for _, name in ipairs(missing) do
			local tmp = dir .. name .. ".part"
			os.remove(tmp)
			UI.download(url .. name, tmp, function(_, status)
				if status ~= dlstatus.STATUSEX_ENDDOWNLOAD then
					return
				end
				left = left - 1
				if left > 0 then
					return
				end
				local ok = true
				for _, file in ipairs(missing) do
					ok = ok and UI.verified(dir .. file .. ".part", file)
				end
				for _, file in ipairs(missing) do
					if ok then
						os.remove(dir .. file)
						ok = os.rename(dir .. file .. ".part", dir .. file)
					end
					os.remove(dir .. file .. ".part")
				end
				UI.mimguiReady = ok and "installed" or "failed" -- дальше - в основном потоке
			end)
		end
		return true
	end

	-- Каждый кадр на сервере с поддержкой, пока меню нет
	function UI.waitMimgui()
		if not UI.mimguiAt then
			UI.installMimgui()
		end
		local ready = UI.mimguiReady
		if not ready then
			return
		end
		UI.mimguiReady, UI.mimguiAt = nil, -math.huge
		if ready == "installed" then
			initMenu()
			chat(imgui and "Меню готово: " .. hl("/bwp") .. "."
				or "Меню не запустилось: перезапустите игру. Не помогло - установите " .. hl("Visual C++ 2015-2022 x86") .. " и " .. hl("DirectX 9") .. ".")
		else
			chat("Не удалось скачать " .. hl("mimgui") .. " для меню. Повторить: " .. hl("/bwp") .. ".")
		end
	end

	function toggleMenu()
		if not imgui then
			UI.installMimgui()
			chat("Для меню скачивается " .. hl("mimgui") .. ", подождите несколько секунд.")
			return
		end
		SS.open[0] = false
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
	SS.reset()
	serverFeatures = 0
	sentTyping = false
	typing = {}
	tracersEnabled = false
	tracers = {}
	clearTint()
	Skins.reset()
	Skins.maps.reset()
	Skins.vehicles.reset()
	-- Команду держим только на сервере, который подтвердил трассера: на чужом /tracers - его
	if tracersCommand then
		sampUnregisterChatCommand("tracers")
		tracersCommand = false
	end
	if SS.command then
		sampUnregisterChatCommand("hudedit")
		SS.command = nil
	end
	if menuCommand then
		sampUnregisterChatCommand("bwp")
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
			menuCommand = sampRegisterChatCommand("bwp", toggleMenu)
			sampRegisterChatCommand("sfrp", toggleMenu) -- прежнее имя
			if not sampIsChatCommandDefined("hudedit") then
				SS.command = sampRegisterChatCommand("hudedit", toggleMenu)
			end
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

	elseif id == ID_SKIN and has(F_SKINS) then
		Skins.onSkin(bs)

	elseif id == ID_SKIN_MANIFEST and has(F_SKINS) then
		Skins.onManifest(bs)

	elseif id == 1010 and has(64) then
		Skins.vehicles.assign(bs)
	elseif id == 1011 and has(64) then
		Skins.vehicles.manifest(raknetBitStreamReadInt32(bs))
	elseif id == Skins.maps.ID_MANIFEST and has(Skins.maps.FEATURE) then
		Skins.maps.onManifest(bs)
	end
end

local joined = false             -- пришёл InitGame: представиться заново

function onReceiveRpc(id, bs)
	if id == RPC_INIT_GAME then
		joined = true
		return
	end
	-- ScmEvent: не передаём GTA визуальный тюнинг уже заменённой машины.
	-- Снятие ранее установленных деталей оставляем игре, сверяем живые узлы в process.
	if id == 96 then
		local ok, skip = pcall(function()
			raknetBitStreamResetReadPointer(bs)
			raknetBitStreamReadInt16(bs)
			local event = raknetBitStreamReadInt32(bs)
			local vehicle = raknetBitStreamReadInt32(bs)
			return Skins.vehicles.skipMod(vehicle, event, raknetBitStreamReadInt32(bs))
		end)
		raknetBitStreamResetReadPointer(bs)
		if ok and skip then return false end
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
			Skins.forget(entityId) -- при новом стриме сервер пришлёт скин снова
		else
			Skins.vehicles.forget(entityId)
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
		Skins.vehicles.reset()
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
	if script == thisScript() then
		pcall(SS.fp.remove) -- и при выходе: игра ещё может нарисовать кадр, а Lua уже нет
	end
	if script == thisScript() and quitGame then
		local ok, err = pcall(Skins.maps.installCollision)
		if not ok then
			log("maps: collision not installed: %s", tostring(err))
		end
	end
	if script == thisScript() and cfgDirtyAt then
		saveConfig()
	end
	if script == thisScript() and not quitGame then
		pcall(UI.hideAfk, false)
		SS.reset()
		Skins.vehicles.reset()
		detachAll()
		clearTint()
		hideRain(false)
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
	local newsAt                -- когда показать изменения после обновления
	local infoAt                -- когда написать в чат о скрипте (после входа)
	local lastTick = localClock()
	local resumeUntil = 0
	local nextHandling = 0

	while true do
		wait(0)

		local ok, err = pcall(function()
			local now = localClock()

			-- Свёрнуто / пауза / большой разрыв кадров (ALT+TAB) - ждём и не трогаем память
			if updateReady and UI.finishUpdate(now) then
				return
			end
			UI.pumpDownloads(now)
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
				SS.reset()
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
				newsAt = now + 60
			end
			wasConnected = connected
			hideRain(connected and serverFeatures ~= 0 and cfg.mode ~= SNOW_OFF)
			SS.fp.tick(now, connected and serverFeatures ~= 0)

			if paused or now < resumeUntil then
				return
			end

			if not connected then
				return
			end

			if serverFeatures ~= 0 then
				local okSS, errSS = pcall(SS.tick, now)
				if not okSS then
					SS.reset()
					log("FastSS: %s", tostring(errSS))
				end
			end
			if serverFeatures ~= 0 and not SS.open then
				UI.waitMimgui()
			end
			if not versionChecked and cfg.check_updates == 1 and now - started >= VERSION_CHECK_DELAY then
				versionChecked = true
				checkVersion()
			end
			if infoAt and now >= infoAt then
				infoAt = nil
				if serverFeatures ~= 0 and cfg.join_info == 1 then
					chat(string.format("Скрипт %s | Версия: %s | Настройки: %s", hl("master-script"), hl(VERSION), hl("/bwp")))
				end
			end
			if newsAt and now >= newsAt and serverFeatures ~= 0 and UI.showNews() then
				newsAt = nil
			end
			-- Только на нашем сервере (он ответил на приветствие)
			if updateVersion and not updateNotified and serverFeatures ~= 0 then
				updateNotified = true
				chat(string.format("Вышла новая версия: %s (у вас %s) | Обновить: %s", hl(updateVersion), hl(VERSION), hl("/bwp")))
			end

			updateTyping()
			-- F10 в SA-MP прячет интерфейс, на снимках FastSS эти значки тоже не нужны
			local hideTags = isKeyDown(0x79) or SS.frame or SS.pending ~= nil
			UI.hideAfk(hideTags)
			drawTyping(hideTags)
			updateTint()
			Skins.process(now)
			Skins.maps.process(now)
			Skins.vehicles.process()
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
