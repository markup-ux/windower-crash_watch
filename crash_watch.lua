_addon.name = 'crash_watch'
_addon.author = 'markup-ux'
_addon.version = '2.0.0'
_addon.commands = {'crashwatch', 'cw'}

-- Client-side crash trace (flush-on-write; survives hard crashes).
-- Logs: Windower/logs/crash_watch_latest.log
--       Windower/logs/crash_watch_session_<stamp>.log
--
-- Verbosity: //cw level minimal|normal|debug  (default in data/settings.xml)

require('chat')
local files = require('files')
local config = require('config')
local packets = require('packets')
local res = require('resources')

local defaults = {
    Level = 'normal',
    HeartbeatSeconds = 15,
    EntityScanSeconds = 30,
    MaxLatestLogBytes = 5242880,
    MaxSessionFiles = 20,
    HeartbeatEntityScan = false,
    ChatKeywords = {
        'error', 'Error',
        'Unable to see', 'invisible',
        'Treasure', 'treasure',
        'Aggro', 'aggro', 'engaged', 'Engaged', 'claim', 'Claim',
        'Dynamis', 'charge',
    },
}

local settings = config.load(defaults)

local VERBOSITY = {minimal = 1, normal = 2, debug = 3}
local SESSION_STAMP = os.date('%Y%m%d_%H%M%S')
local latest_log = files.new('../../logs/crash_watch_latest.log', true)
local session_log = files.new(('../../logs/crash_watch_session_%s.log'):format(SESSION_STAMP), true)

local booted = false
local writes_since_rotate_check = 0
local chunk_counts = {}
local job_change_burst_until = 0
local player_id = nil
local last_heartbeat = 0
local last_entity_scan = 0
local last_hp = nil
local last_tp = nil
local engaged_mobs = {}
local charreq2_counts = {}
local charreq2_logged = {}
local phantom_slots = {}
local ring = {data = {}, pos = 0, count = 0}
local RING_MAX = 80
local SCAN_MIN_INDEX = 500

local ACTION_IN = {
    [1] = 'melee',
    [2] = 'ranged_finish',
    [3] = 'ws_finish',
    [4] = 'cast_finish',
    [6] = 'ja',
    [7] = 'ws_start',
    [8] = 'cast_start',
    [11] = 'mob_tp',
    [12] = 'ranged_start',
}

local OUT_ACTION = {
    [0x00] = 'npc_interact',
    [0x02] = 'engage',
    [0x03] = 'magic_cast',
    [0x04] = 'disengage',
    [0x05] = 'call_for_help',
    [0x07] = 'weaponskill',
    [0x09] = 'job_ability',
    [0x0F] = 'switch_target',
    [0x10] = 'ranged',
}

local PLAYER_STATUS = {
    [0] = 'idle',
    [1] = 'engaged',
    [33] = 'resting',
    [44] = 'casting',
}

local CHUNK_HINTS = {
    [0x00A] = 'zone_in',
    [0x00B] = 'zone_update',
    [0x00E] = 'entity_update',
    [0x017] = 'chat_std',
    [0x01E] = 'battle2',
    [0x028] = 'action',
    [0x029] = 'action_message',
    [0x02A] = 'entity_update',
    [0x037] = 'party',
    [0x038] = 'party_map',
    [0x01B] = 'job_info',
    [0x050] = 'equip_list',
    [0x061] = 'clistatus',
    [0x062] = 'clistatus2',
    [0x063] = 'char_stats',
    [0x067] = 'char_job',
    [0x0AA] = 'magic_data',
    [0x0AC] = 'command_data',
    [0x100] = 'myroom_job',
    [0x119] = 'abil_recast',
    [0x076] = 'party_buffs',
    [0x0DF] = 'status',
    [0x0E0] = 'status_extra',
}

local function verbosity_rank(name)
    return VERBOSITY[name] or VERBOSITY.normal
end

local function verbosity_at_least(name)
    return verbosity_rank(settings.Level) >= verbosity_rank(name)
end

local function stamp()
    return os.date('%Y-%m-%d %H:%M:%S')
end

local function log_path(rel)
    return windower.addon_path .. rel
end

local function file_size(full_path)
    local fh = io.open(full_path, 'rb')
    if not fh then
        return 0
    end
    local size = fh:seek('end')
    fh:close()
    return size or 0
end

local function rotate_latest_if_needed()
    local rel = '../../logs/crash_watch_latest.log'
    local full = log_path(rel)
    local max_bytes = settings.MaxLatestLogBytes or 0
    if max_bytes <= 0 or file_size(full) < max_bytes then
        return
    end

    local backup = log_path('../../logs/crash_watch_latest.old.log')
    os.remove(backup)
    os.rename(full, backup)
    latest_log:create()
end

local function prune_session_logs()
    local max_files = settings.MaxSessionFiles or 0
    if max_files <= 0 then
        return
    end

    local logs_dir = log_path('../../logs/')
    if not windower.dir_exists(logs_dir) then
        return
    end

    local sessions = {}
    for _, name in pairs(windower.get_dir(logs_dir)) do
        if name:match('^crash_watch_session_.+%.log$') then
            local full = logs_dir .. name
            sessions[#sessions + 1] = {path = full, name = name}
        end
    end

    if #sessions <= max_files then
        return
    end

    table.sort(sessions, function(a, b)
        return a.name < b.name
    end)

    for i = 1, #sessions - max_files do
        os.remove(sessions[i].path)
    end
end

local function append_logs(formatted)
    writes_since_rotate_check = writes_since_rotate_check + 1
    if writes_since_rotate_check >= 100 then
        writes_since_rotate_check = 0
        rotate_latest_if_needed()
    end

    latest_log:append(formatted, true)
    session_log:append(formatted, true)
end

local function push_ring(line)
    ring.pos = ring.pos % RING_MAX + 1
    ring.data[ring.pos] = line
    if ring.count < RING_MAX then
        ring.count = ring.count + 1
    end
end

local function ring_entries()
    local out = {}
    if ring.count == 0 then
        return out
    end

    local start = ring.count < RING_MAX and 1 or (ring.pos % RING_MAX + 1)
    for i = 0, ring.count - 1 do
        local idx = ((start - 1 + i) % RING_MAX) + 1
        out[#out + 1] = ring.data[idx]
    end
    return out
end

local function write_line(line, level, skip_ring)
    local tagged = level and ('[%s] %s'):format(level, line) or line
    append_logs(('%s %s\n'):format(stamp(), tagged))
    if not skip_ring then
        push_ring(tagged)
    end
end

local function write_warn(line)
    write_line(line, 'WARN')
end

local function write_alert(line)
    write_line(line, 'ALERT')
    dump_ring('alert')
end

local function refresh_player_id()
    local player = windower.ffxi.get_player()
    player_id = player and player.id or nil
    return player
end

local function zone_label(zone_id)
    if not zone_id then
        return '?'
    end
    local entry = res.zones[zone_id]
    return entry and entry.en or tostring(zone_id)
end

local function mob_distance(mob)
    if not mob or not mob.distance then
        return nil
    end
    return math.sqrt(mob.distance)
end

local function is_player_entity(id)
    return player_id and id == player_id
end

local function entity_desc(id, index)
    local mob = nil
    if id and id > 0 then
        mob = windower.ffxi.get_mob_by_id(id)
    end
    if not mob and index and index > 0 then
        mob = windower.ffxi.get_mob_by_index(index)
    end
    if not mob then
        if id and id > 0 then
            return string.format('id:%s ?', id)
        end
        if index and index > 0 then
            return string.format('idx:%s ?', index)
        end
        return '?'
    end

    local dist = mob_distance(mob)
    local valid = mob.valid_target and 'valid' or 'invalid'
    return string.format('%s idx=%s id=%s st=%s hpp=%s claim=%s dist=%s %s',
        mob.name or '?',
        tostring(mob.index or '?'),
        tostring(mob.id or '?'),
        tostring(mob.spawn_type or '?'),
        tostring(mob.hpp or '?'),
        tostring(mob.claim_id or 0),
        tostring(dist and math.floor(dist * 10) / 10 or '?'),
        valid)
end

local function player_tag()
    local player = refresh_player_id()
    if not player then
        return 'no_player'
    end
    local status = PLAYER_STATUS[player.status] or tostring(player.status)
    return string.format('%s L%d/%d zone=%s(%s) tp=%s status=%s',
        player.name or '?',
        player.main_level or 0,
        player.sub_level or 0,
        zone_label(player.zone),
        tostring(player.zone or '?'),
        tostring(player.tp or '?'),
        status)
end

function dump_ring(reason)
    write_line(('=== ring_dump reason=%s count=%d ==='):format(reason or 'manual', ring.count), nil, true)
    for _, entry in ipairs(ring_entries()) do
        write_line(('ring %s'):format(entry), nil, true)
    end
    write_line('=== ring_dump end ===', nil, true)
end

local function loaded_addon_names()
    if type(windower.addons) ~= 'table' or type(windower.addons.list) ~= 'function' then
        return nil
    end

    local ok, list = pcall(windower.addons.list)
    if not ok or type(list) ~= 'table' then
        return nil
    end

    local names = {}
    if type(list.it) == 'function' then
        for name in list:it() do
            names[#names + 1] = tostring(name)
        end
    else
        for key, value in pairs(list) do
            if type(value) == 'string' then
                names[#names + 1] = value
            elseif type(key) == 'string' then
                names[#names + 1] = key
            end
        end
    end

    table.sort(names)
    return names
end

local function write_environment_snapshot(prefix)
    prefix = prefix or 'env'
    write_line(('=== %s snapshot ==='):format(prefix))
    write_line(('version=%s level=%s session=%s'):format(_addon.version, settings.Level, SESSION_STAMP))
    write_line('windower=' .. tostring(windower.windower_path))

    local ui = windower.get_windower_settings()
    if ui then
        write_line(string.format('screen=%sx%s', tostring(ui.ui_x_res or '?'), tostring(ui.ui_y_res or '?')))
    end

    local info = windower.ffxi.get_info()
    if info then
        write_line(string.format('ffxi logged_in=%s zone=%s(%s)',
            tostring(info.logged_in),
            zone_label(info.zone),
            tostring(info.zone)))
    end

    local addons = loaded_addon_names()
    if addons then
        write_line('loaded_addons=' .. table.concat(addons, ','))
    end

    write_line('player | ' .. player_tag())
    write_line(('=== %s end ==='):format(prefix))
end

local function note_phantom_slot(index, mob)
    if not index or index < SCAN_MIN_INDEX then
        return
    end

    local key = tostring(index)
    local count = (phantom_slots[key] or 0) + 1
    phantom_slots[key] = count

    if count == 1 or count % 3 == 0 then
        write_warn(string.format('phantom_slot idx=%s %s seen=%d | %s',
            key,
            entity_desc(mob and mob.id, mob and mob.index),
            count,
            player_tag()))
    end
end

local function scan_entities(reason, full)
    local player = refresh_player_id()
    if not player then
        write_line('entity_scan skipped (no player) reason=' .. tostring(reason))
        return 0
    end

    local mob_array = windower.ffxi.get_mob_array()
    local phantoms = 0
    local far_targets = 0
    local chest_phantoms = 0

    for index, mob in pairs(mob_array) do
        if mob and mob.name and mob.name ~= '' and not is_player_entity(mob.id) then
            local dist = mob_distance(mob)
            local hidden = mob.status == 0 and mob.hpp == 0
            local suspicious = (index >= SCAN_MIN_INDEX)
                or (mob.name == 'Treasure Chest' or mob.name == 'Treasure_Chest')
                or (not mob.valid_target and dist and dist > 50)
                or hidden

            if suspicious then
                phantoms = phantoms + 1
                if mob.name == 'Treasure Chest' or mob.name == 'Treasure_Chest' then
                    chest_phantoms = chest_phantoms + 1
                end
                if full or index >= SCAN_MIN_INDEX then
                    write_warn(string.format('entity_scan[%s] %s | %s',
                        tostring(reason),
                        entity_desc(mob.id, mob.index),
                        player_tag()))
                end
                note_phantom_slot(index, mob)
            end

            if dist and dist > 100 and mob.valid_target then
                far_targets = far_targets + 1
            end
        end
    end

    write_line(string.format('entity_scan[%s] phantoms=%d chest_phantoms=%d far_valid=%d | %s',
        tostring(reason),
        phantoms,
        chest_phantoms,
        far_targets,
        player_tag()))

    if chest_phantoms > 0 then
        write_warn(string.format('treasure_chest_phantom count=%d | %s', chest_phantoms, player_tag()))
    end

    return phantoms
end

local function combat_snapshot(trigger)
    if not verbosity_at_least('normal') then
        return
    end

    local player = refresh_player_id()
    if not player then
        return
    end

    local target = windower.ffxi.get_mob_by_target('t')
    local target_desc = target and entity_desc(target.id, target.index) or 'none'

    write_line(string.format('combat_snapshot trigger=%s target=%s | %s', trigger, target_desc, player_tag()))

    local engaged = 0
    for mob_id in pairs(engaged_mobs) do
        engaged = engaged + 1
        write_line(string.format('combat_snapshot engaged=%s | %s', entity_desc(mob_id, nil), player_tag()))
    end
    if engaged == 0 then
        write_line('combat_snapshot engaged=none | ' .. player_tag())
    end

    scan_entities('combat_' .. trigger, false)
end

local function log_chunk(direction, id, data)
    if not verbosity_at_least('debug') then
        return
    end

    local hint = CHUNK_HINTS[id] or ''
    local key = string.format('%s:%03X', direction, id)
    chunk_counts[key] = (chunk_counts[key] or 0) + 1

    local always = id == 0x01E or id == 0x0DF or id == 0x0E0 or id == 0x017 or id == 0x00A or id == 0x00B
        or id == 0x01B or id == 0x050 or id == 0x061 or id == 0x062 or id == 0x0AA or id == 0x0AC or id == 0x119
    local burst = os.clock() <= job_change_burst_until
    if not always and not burst and chunk_counts[key] % 25 ~= 1 then
        return
    end

    write_line(string.format('chunk %s 0x%03X %s | %s', direction, id, hint, player_tag()))

    if direction == 'in' and id == 0x01B and os.clock() <= job_change_burst_until and data and #data >= 0x64 then
        local mjob = data:byte(9)
        local enc = data:unpack('I', 0x61) % 0x10000
        write_line(string.format('job_info_burst mjob=%s enc=0x%04X | %s', tostring(mjob), enc, player_tag()))
    end

    if direction == 'in' and id == 0x063 and os.clock() <= job_change_burst_until and data and #data >= 6 then
        local misc_type = data:unpack('H', 5)
        write_line(string.format('miscdata_burst type=0x%04X | %s', misc_type, player_tag()))
    end
end

local function log_entity_update(data)
    if not data or #data < 0x34 then
        return
    end

    local ok, packet = pcall(packets.parse, 'incoming', data)
    if not ok or not packet then
        write_line('entity_update parse_failed | ' .. player_tag())
        return
    end

    local npc_id = packet.NPC
    local index = packet.Index
    local mask = packet.Mask or 0
    local hidden = bit.band(mask, 0x20) ~= 0
    local has_name = bit.band(mask, 0x08) ~= 0
    local high_slot = index >= SCAN_MIN_INDEX
    local interesting = hidden or high_slot or (has_name and verbosity_at_least('debug'))

    if not interesting then
        return
    end

    local state = hidden and 'hide' or (has_name and 'name' or 'update')
    write_line(string.format('entity_update %s mask=0x%02X %s | %s',
        state,
        mask,
        entity_desc(npc_id, index),
        player_tag()))

    if hidden and high_slot then
        write_warn(string.format('entity_hide high_slot idx=%s id=%s | %s',
            tostring(index), tostring(npc_id), player_tag()))
    end
end

local function log_action_message(data)
    if not verbosity_at_least('debug') then
        return
    end
    if not data or #data < 0x1A then
        return
    end

    local actor_id = data:unpack('I', 0x05)
    local target_id = data:unpack('I', 0x09)
    local param1 = data:unpack('I', 0x0D)
    local actor_index = data:unpack('H', 0x15)
    local target_index = data:unpack('H', 0x17)
    local message_id = data:unpack('H', 0x19) % 32768

    write_line(string.format(
        'action_msg id=%u actor=%s target=%s p1=%s | %s',
        message_id,
        entity_desc(actor_id, actor_index),
        entity_desc(target_id, target_index),
        tostring(param1),
        player_tag()))
end

local function log_parsed_action(act, source)
    if not act or not verbosity_at_least('normal') then
        return
    end

    refresh_player_id()

    local actor_id = act.actor_id
    local category = act.category
    local cat_name = ACTION_IN[category] or tostring(category)
    local actor_label = entity_desc(actor_id, nil)
    local actor_is_player = is_player_entity(actor_id)

    local target_parts = {}
    local targets_player = false
    for _, target in ipairs(act.targets or {}) do
        if is_player_entity(target.id) then
            targets_player = true
        end
        target_parts[#target_parts + 1] = entity_desc(target.id, nil)
    end

    local target_str = table.concat(target_parts, '; ')
    if target_str == '' then
        target_str = '-'
    end

    write_line(string.format(
        'action[%s] cat=%s (%s) actor=%s targets=[%s] param=%s recast=%s | %s',
        source,
        tostring(category),
        cat_name,
        actor_label,
        target_str,
        tostring(act.param or '?'),
        tostring(act.recast or '?'),
        player_tag()))

    if not actor_is_player and targets_player and (category == 1 or category == 8 or category == 11 or category == 12) then
        if not engaged_mobs[actor_id] then
            engaged_mobs[actor_id] = true
            write_line(string.format('AGGRO mob=%s cat=%s | %s', actor_label, cat_name, player_tag()))
            combat_snapshot('aggro')
        end
    end

    if actor_is_player and (category == 4 or category == 8) then
        combat_snapshot('player_' .. cat_name)
    end
end

local function log_outgoing_action(data)
    local ok, packet = pcall(packets.parse, 'outgoing', data)
    if not ok or not packet then
        write_line('out_action parse_failed | ' .. player_tag())
        return
    end

    local category = packet.Category
    local cat_name = OUT_ACTION[category] or tostring(category)
    local target_id = packet.Target
    local target_index = packet['Target Index']
    local target_label = entity_desc(target_id, target_index)

    if verbosity_at_least('normal') then
        write_line(string.format(
            'out_action cat=%s (%s) target=%s param=%s | %s',
            tostring(category),
            cat_name,
            target_label,
            tostring(packet.Param or '?'),
            player_tag()))
    end

    if category == 0x02 then
        write_line(string.format('ENGAGE target=%s | %s', target_label, player_tag()))
        combat_snapshot('engage')
    elseif category == 0x04 then
        engaged_mobs = {}
        write_line('DISENGAGE | ' .. player_tag())
    elseif category == 0x03 then
        local spell = res.spells[packet.Param]
        local spell_name = spell and spell.en or tostring(packet.Param)
        write_line(string.format('CAST_START spell=%s (%s) target=%s | %s',
            spell_name, tostring(packet.Param), target_label, player_tag()))
        combat_snapshot('cast_start')

        local target = windower.ffxi.get_mob_by_id(target_id) or windower.ffxi.get_mob_by_index(target_index)
        local dist = mob_distance(target)
        if dist and dist > 50 then
            write_warn(string.format('far_cast target_dist=%.1f spell=%s target=%s | %s',
                dist,
                spell_name,
                target_label,
                player_tag()))
        end
    end
end

local function log_charreq2(data)
    local ok, packet = pcall(packets.parse, 'outgoing', data)
    if not ok or not packet then
        write_line('charreq2 parse_failed | ' .. player_tag())
        return
    end

    local index = packet['NPC Index']
    local npc_id = packet['NPC ID']
    local npc_type = packet['Reported NPC type']
    local local_mob = windower.ffxi.get_mob_by_index(index)
    local local_id = local_mob and local_mob.id or nil
    local mismatch = local_id and npc_id and local_id ~= npc_id

    local key = string.format('%s:%s', tostring(index), tostring(npc_id))
    charreq2_counts[key] = (charreq2_counts[key] or 0) + 1
    local count = charreq2_counts[key]
    local first_seen = not charreq2_logged[key]
    if first_seen then
        charreq2_logged[key] = true
    end

    local should_log = verbosity_at_least('debug') or first_seen or count >= 2 or mismatch
    if should_log then
        write_line(string.format(
            'CHARREQ2 idx=%s id=%s type=%s entity=%s local_id=%s mismatch=%s count=%d | %s',
            tostring(index),
            tostring(npc_id),
            tostring(npc_type),
            entity_desc(npc_id, index),
            tostring(local_id or '?'),
            tostring(mismatch),
            count,
            player_tag()))
    end

    if count >= 2 then
        write_warn(string.format('CHARREQ2 repeat count=%d key=%s | %s', count, key, player_tag()))
    end
    if count >= 3 then
        write_alert(string.format('CHARREQ2 burst count=%d key=%s | %s', count, key, player_tag()))
    end

    if index and index >= SCAN_MIN_INDEX then
        note_phantom_slot(index, local_mob)
    end
end

local function boot_banner()
    if booted then
        return
    end
    booted = true

    prune_session_logs()
    write_environment_snapshot('boot')
    write_line('latest=../../logs/crash_watch_latest.log')
    write_line('session=../../logs/crash_watch_session_' .. SESSION_STAMP .. '.log')
end

local function log_target(index)
    if not index or index == 0 then
        write_line('target cleared | ' .. player_tag())
        return
    end

    local mob = windower.ffxi.get_mob_by_index(index)
    if not mob then
        write_line(string.format('target idx=%s (no mob data) | %s', tostring(index), player_tag()))
        return
    end

    write_line(string.format('target %s | %s', entity_desc(mob.id, mob.index), player_tag()))

    if index >= SCAN_MIN_INDEX then
        write_warn(string.format('target high_slot idx=%s | %s', tostring(index), player_tag()))
    end
end

local function write_snapshot()
    write_environment_snapshot('manual')
    local target = windower.ffxi.get_mob_by_target('t')
    write_line('snapshot target=' .. (target and entity_desc(target.id, target.index) or 'none') .. ' | ' .. player_tag())
    scan_entities('snapshot', true)
    dump_ring('snapshot')
end

local function set_level(level)
    level = level and level:lower() or ''
    if not VERBOSITY[level] then
        return false
    end
    settings.Level = level
    config.save(settings, 'all')
    write_line('level set to ' .. level .. ' | ' .. player_tag())
    return true
end

windower.register_event('load', function()
    boot_banner()
end)

windower.register_event('unload', function()
    write_line('event unload | ' .. player_tag())
    dump_ring('unload')
end)

windower.register_event('login', function()
    engaged_mobs = {}
    charreq2_counts = {}
    charreq2_logged = {}
    phantom_slots = {}
    last_hp = nil
    last_tp = nil
    write_line('event login | ' .. player_tag())
end)

windower.register_event('logout', function()
    write_line('event logout | ' .. player_tag())
    dump_ring('logout')
end)

windower.register_event('zone change', function(new_id, old_id)
    engaged_mobs = {}
    charreq2_counts = {}
    charreq2_logged = {}
    write_line(string.format('event zone_change %s(%s) -> %s(%s) | %s',
        zone_label(old_id), tostring(old_id),
        zone_label(new_id), tostring(new_id),
        player_tag()))
    scan_entities('zone_change', true)
end)

windower.register_event('target change', function(index)
    log_target(index)
end)

windower.register_event('tp change', function(new_tp)
    if not verbosity_at_least('debug') then
        return
    end
    if last_tp == new_tp then
        return
    end
    last_tp = new_tp
    write_line(string.format('event tp_change tp=%s | %s', tostring(new_tp), player_tag()))
end)

windower.register_event('hp change', function(new_hp)
    if not verbosity_at_least('debug') then
        return
    end
    if last_hp == new_hp then
        return
    end
    last_hp = new_hp
    write_line(string.format('event hp_change hp=%s | %s', tostring(new_hp), player_tag()))
end)

windower.register_event('status change', function(new_status, old_status)
    local new_name = PLAYER_STATUS[new_status] or tostring(new_status)
    local old_name = PLAYER_STATUS[old_status] or tostring(old_status)
    write_line(string.format('event status_change %s -> %s | %s', old_name, new_name, player_tag()))
    if new_status == 44 then
        combat_snapshot('status_casting')
    end
end)

windower.register_event('action', function(act)
    log_parsed_action(act, 'event')
end)

windower.register_event('incoming chunk', function(id, data, _, injected, blocked)
    if blocked or injected then
        return
    end

    if id == 0x029 then
        log_action_message(data)
        return
    end

    if id == 0x00E then
        log_entity_update(data)
    end

    log_chunk('in', id, data)
end)

windower.register_event('outgoing chunk', function(id, data, _, injected, blocked)
    if blocked or injected then
        return
    end

    if id == 0x017 then
        log_charreq2(data)
        return
    end

    if id == 0x01A then
        log_outgoing_action(data)
        return
    end

    if id == 0x015 or id == 0x033 or id == 0x01B or id == 0x050 or id == 0x100 then
        log_chunk('out', id, data)
    end

    if id == 0x100 then
        job_change_burst_until = os.clock() + 8
        if verbosity_at_least('debug') then
            write_line('job_change_burst start | ' .. player_tag())
        end
    end
end)

windower.register_event('incoming text', function(_, text, _, _, blocked)
    if blocked or text == '' then
        return
    end

    local plain = text:strip_colors()
    for _, needle in ipairs(settings.ChatKeywords or {}) do
        if plain:find(needle, 1, true) then
            write_line('chat ' .. plain .. ' | ' .. player_tag())
            return
        end
    end
end)

windower.register_event('time change', function()
    local now = os.time()
    local heartbeat = settings.HeartbeatSeconds or 15
    if now - last_heartbeat < heartbeat then
        return
    end
    last_heartbeat = now
    write_line('heartbeat | ' .. player_tag())

    local scan_interval = settings.EntityScanSeconds or 30
    local scan_on_heartbeat = settings.HeartbeatEntityScan or verbosity_at_least('debug')
    if scan_on_heartbeat and now - last_entity_scan >= scan_interval then
        last_entity_scan = now
        scan_entities('heartbeat', false)
    end
end)

windower.register_event('addon command', function(command, ...)
    local args = {...}
    command = command and command:lower() or ''

    if command == 'status' then
        write_line('status request | ' .. player_tag())
        windower.add_to_chat(207, '[crash_watch] v' .. _addon.version .. ' level=' .. settings.Level .. ' session=' .. SESSION_STAMP)
        windower.add_to_chat(207, '[crash_watch] logs in Windower/logs/crash_watch_*.log')
    elseif command == 'flush' then
        write_line('manual flush | ' .. player_tag())
        windower.add_to_chat(207, '[crash_watch] flushed log line')
    elseif command == 'dump' then
        dump_ring('manual')
        windower.add_to_chat(207, '[crash_watch] ring buffer dumped')
    elseif command == 'scan' then
        local count = scan_entities('manual', true)
        windower.add_to_chat(207, ('[crash_watch] entity scan found %d suspicious entries'):format(count))
    elseif command == 'snapshot' then
        write_snapshot()
        windower.add_to_chat(207, '[crash_watch] snapshot written to log')
    elseif command == 'level' then
        local level = args[1]
        if set_level(level) then
            windower.add_to_chat(207, '[crash_watch] verbosity set to ' .. settings.Level)
        else
            windower.add_to_chat(167, '[crash_watch] usage: //cw level minimal|normal|debug')
        end
    else
        windower.add_to_chat(207, '[crash_watch] commands: status flush dump scan snapshot level')
    end
end)

boot_banner()
