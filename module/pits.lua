--[[
  Killing pits.

  processDamageFromKillingPit(unit) (thiscall on BuildingsState) runs for every unit that steps
  onto a new tile. A pit that has not been sprung (building +0x12C = 0) hurts that one unit and
  is then marked sprung; a sprung pit hurts nobody, though its open picture stays on the map.

  * hit_stacked: when a pit springs, every other unit standing on its tile goes through the same
    function at once (with the "sprung" test skipped), so the same checks and damage apply.
  * open_damage: a sprung pit still hurts a unit that steps in: while it springs with this share
    (in percent) of the pit's damage, then a third of that in the first half of its open time and
    a ninth in the second half (each stage a third of the one before).
  * damage: the pit's full damage (0 keeps the game's or another module's value).
  * open_time: how long an open pit stays (percent of the game's 2000 updates) before it is gone.

  The function's start is hooked by Improved Tunnelers (tunnellers digging are safe), so the
  pattern starts after it; the damage instruction's number is set by Rebalancer (0 included), so
  this runs after every module's enable and reads it then.
]]

local pits = {}

local AOB = "69 F6 90 04 00 00 8B 86 ? ? ? ? 0F BF 04 45 ? ? ? ? 33 D2 3B C2 0F 84"
local START = -5                -- push esi / mov esi, [esp+8]
local UNIT_TILE = 0x0B          -- mov eax, [esi + unit tile]
local CHECK = 0x8A              -- cmp word [edi + sprung], dx / jne <out>
local CHECK_SIZE = 13
local OUT = 0x14B               -- pop ebx ...
local DAMAGE = 0xCE             -- add dword [esi + health], <damage>
local DAMAGE_SIZE = 10
local SPRUNG = 0x144            -- mov word [edi + sprung], bx
local SPRUNG_SIZE = 7

local CHECK_SCRIPT = [[
  mov [THIS], ecx
  mov byte [OPEN_HIT], 0
  cmp word [edi + PIT_SPRUNG], dx
  je check_on
  cmp byte [FORCE], 0
  je check_open
  mov byte [OPEN_HIT], 1          ; another unit on the springing pit: springing damage only
  jmp check_on
check_open:
  cmp byte [OPEN_ON], 0
  je check_out
  mov byte [OPEN_HIT], 1
  cmp word [edi + PIT_SPRUNG], 1
  je check_on
  cmp word [edi + PIT_SPRUNG], 2
  jne check_out
  mov byte [OPEN_HIT], 2
  cmp word [edi + PIT_OPEN_TIME], HALF_TIME
  jb check_on
  mov byte [OPEN_HIT], 3
check_on:
  jmp NEXT
check_out:
  jmp PIT_OUT
]]

-- the damage by stage (OPEN_HIT): 0 armed, 1 springing, 2 open (first half), 3 open (second half)
local DAMAGE_SCRIPT = [[
  movzx eax, byte [OPEN_HIT]
  mov eax, [DAMAGES + eax * 4]
  add dword [esi + HEALTH], eax
  jmp NEXT
]]

-- Only a pit that was armed is marked sprung (bx = 1). The pit's state (+0x12C): 0 armed, 1
-- springing (its opening pictures, by a frame count), 2 open (gone after a while), -1 / -2 closing.
-- Writing 1 again into an open pit restarts the opening with a frame count past the end of its
-- picture list, and the game draws a picture that is not there (a crash).
-- esp: ebx, edi, esi, return, unit (the function pushed esi, edi, ebx)
local SPRUNG_SCRIPT = [[
  cmp byte [FORCE], 0
  jne sprung_done
  cmp byte [OPEN_HIT], 0
  jne sprung_done
  mov word [edi + PIT_SPRUNG], bx
  cmp byte [STACK_ON], 0
  je sprung_done
  pushad
  mov ebp, [esp + 0x30]
  imul eax, ebp, 0x490
  mov edx, [UNITS + UNIT_TILE + eax]
  mov byte [FORCE], 1
  mov ebx, 1
sprung_loop:
  cmp ebx, MAX_UNITS
  jge sprung_end
  cmp ebx, ebp
  je sprung_next
  imul eax, ebx, 0x490
  cmp word [UNITS + 0x8C + eax], 2
  jne sprung_next
  cmp [UNITS + UNIT_TILE + eax], edx
  jne sprung_next
  push edx
  push ebx
  mov ecx, [THIS]
  call FUNCTION
  pop edx
sprung_next:
  inc ebx
  jmp sprung_loop
sprung_end:
  mov byte [FORCE], 0
  popad
sprung_done:
  jmp NEXT
]]

-- UpdateKillingPit, an open pit: add word [eax + open time], si / movzx eax, word [...] /
-- cmp ax, 2000 / jl <still open>
local OPEN_TIME_AOB = "66 01 B0 ? ? ? ? 0F B7 80 ? ? ? ? 66 3D D0 07 0F 8C"
local OPEN_TIME_AT = 0x10
local OPEN_TIME = 2000

pits.openTime = OPEN_TIME      -- the open pit's time in use

function pits.setOpenTime(percent)
  local found, at = pcall(core.AOBScan, OPEN_TIME_AOB)
  if not found or not at then error("the open killing pit's time not found", 0) end
  local time = math.max(2, math.floor(OPEN_TIME * percent / 100 + 0.5))
  core.writeCodeSmallInteger(at + OPEN_TIME_AT, time)
  pits.openTime = time
  return time
end

function pits.install(env, stacked, openPercent, damage)
  local found, at = pcall(core.AOBScan, AOB)
  if not found or not at then error("the killing pit's damage not found", 0) end
  local f = at + START
  env.expectBytes(f + UNIT_TILE, { 0x8B, 0x86 }, "the killing pit's unit tile")
  env.expectBytes(f + CHECK, { 0x66, 0x39, 0x97 }, "the killing pit's sprung test")
  env.expectBytes(f + CHECK + 7, { 0x0F, 0x85 }, "the killing pit's sprung test")
  local sprungField = core.readInteger(f + CHECK + 3)
  if (f + CHECK + 13 + core.readInteger(f + CHECK + 9)) & 0xFFFFFFFF ~= f + OUT then
    error("the killing pit's sprung test is not the code this module knows", 0)
  end
  env.expectBytes(f + OUT, { 0x5B, 0x5F, 0x5E, 0xC2, 0x04, 0x00 }, "the killing pit's end")
  env.expectBytes(f + DAMAGE, { 0x81, 0x86 }, "the killing pit's damage")
  env.expectBytes(f + SPRUNG, { 0x66, 0x89, 0x9F }, "the killing pit's sprung mark")
  if core.readInteger(f + SPRUNG + 3) ~= sprungField then
    error("the killing pit's sprung mark is not the code this module knows", 0)
  end
  local health = core.readInteger(f + DAMAGE + 2)
  local full = core.readInteger(f + DAMAGE + 6)
  if full >= 0x80000000 then full = full - 0x100000000 end
  if damage and damage > 0 then full = -damage end
  if full > 0 then error("the killing pit's damage is not a loss of health", 0) end
  local open = math.floor(full * openPercent / 100 + 0.5)
  local stages = { full, open, math.floor(open / 3 + 0.5), math.floor(open / 9 + 0.5) }
  local units = core.readInteger(f + UNIT_TILE + 2) - 0xD4
  local data = core.allocate(32, true)
  for k, d in ipairs(stages) do core.writeInteger(data + 12 + (k - 1) * 4, d & 0xFFFFFFFF) end
  local v = {
    THIS = data, FORCE = data + 4, OPEN_HIT = data + 5, OPEN_ON = data + 6, STACK_ON = data + 7,
    PIT_SPRUNG = sprungField, HEALTH = health, DAMAGES = data + 12,
    PIT_OPEN_TIME = sprungField + 2, HALF_TIME = pits.openTime // 2,
    UNITS = units, UNIT_TILE = 0xD4, MAX_UNITS = env.maxUnits, FUNCTION = f, PIT_OUT = f + OUT,
  }
  core.writeByte(v.OPEN_ON, (openPercent > 0 and open < 0) and 1 or 0)
  core.writeByte(v.STACK_ON, stacked and 1 or 0)
  v.NEXT = f + CHECK + CHECK_SIZE
  local check = env.assemble(CHECK_SCRIPT, v)
  v.NEXT = f + DAMAGE + DAMAGE_SIZE
  local damage = env.assemble(DAMAGE_SCRIPT, v)
  v.NEXT = f + SPRUNG + SPRUNG_SIZE
  local sprung = env.assemble(SPRUNG_SCRIPT, v)
  env.jumpTo(f + CHECK, check, CHECK_SIZE)
  env.jumpTo(f + DAMAGE, damage, DAMAGE_SIZE)
  env.jumpTo(f + SPRUNG, sprung, SPRUNG_SIZE)
  return full, open
end

return pits
