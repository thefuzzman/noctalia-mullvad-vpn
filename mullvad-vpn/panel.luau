--!nonstrict
-- Mullvad VPN — control panel.
--
-- Reads the service's published state and drives the daemon by writing a
-- command table to "mullvad.cmd". Includes an ASCII world map with a marker
-- on the current exit relay (baked into the text so it needs no positioning).

-- ── local mirrors of service state ─────────────────────────────────────────

local status = {}
local relays = {}
local coords = {}
local selected = { label = "Automatic" }
local settings = {}
local busy = false

-- ── panel-local UI state ──────────────────────────────────────────────────

local query = ""
local expanded = {}
local searchExpanded = {}  -- explicit choices for the current search only
local blinkOn = true
local blinkAccum = 0

-- State-watch callbacks run on a tight CPU budget, so they never render
-- directly: they just mark the panel dirty and onFrameTick does a throttled
-- render. render() itself is a global (defined below).
local pendingRender = false
local lastRenderMs = 0
local function scheduleRender()
  pendingRender = true
end

-- ── world map ─────────────────────────────────────────────────────────────
-- The land mask is precomputed offline from coarse lat/lon boxes into a static
-- COLS×ROWS grid (running the box test at load blew the Luau CPU budget). Each
-- cell samples an upper and a lower half of its latitude band, encoded here as
-- T (top land), B (bottom land), F (both), '.' (ocean); at load the codes are
-- expanded to half-block glyphs █ ▀ ▄ so continents get 2× vertical detail.
-- The marker uses the same equirectangular projection as the grid.

local COLS, ROWS = 92, 22
local SUBROWS = ROWS * 2

local BASE_ENC = {
  "..................................BBBBBBB...................................................",
  ".................................BFFFFFFF...................................................",
  "...BBBBBBB.....BBBBBBBBBBB.......FFFFFFF.......BBBBBBBBBBBBBBFFFFFFFFFFFFFFFFFFFFFBBBBBBBBB.",
  "...FFFFFFFBBBBBFFFFFFFFFFFBBBBBB.TTTTTTTTTT....FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF.",
  "...TTTTTTTFFFFFFFFFFFFFFFFFFFFFF...........BFFFTTFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFTTTTTTTTT.",
  "..........FFFFFFFFFFFFFFFFTTTTTT...........BBFFTFFFFFT....FFFFFFFF..FFFFFFFF..B...B.........",
  "...............FFFFFFFFFFF.................TTTT.TTTTTTTTFFFFFFTTTFFFFFFFFFFFF.FFFF..........",
  "...............TTFFFFTTFFFB...............FFFFFFFFFFFFFFFFFFFF..BFFFFFFFFFFFF...............",
  ".................FFFFFF.FFF...............FFFFFFFFFFFFFFFFFF....TFFFTT.FFFTTTB..............",
  "...................TTTFFFBBBBBB...........FFFFFFFFFF...FFFFT.....FFF...FFF...F..............",
  "..........................FFFFFBBBB.......TTTTTTFFFFFFBFFTT...........BFF.FF.T..............",
  "..........................FFFFFFFFFFF...........FFFFFFFFF.............TTTBFTTT.FFFFFF.......",
  "..........................FFFF.FFFFFF...........TFFFFFTTTBB................BBBBFFFFFF.......",
  "..........................TFFFBFFFFF.............FFFFF...FF................FFFFFFFFFF.......",
  "...........................FFFFTTTTT.............FFFFF.....................FFFFFFFFFF.......",
  "...........................FFFF..................TTTTT.....................TTTTFFFFFF.....FF",
  "...........................FFF.....................................................T....TT..",
  "...........................TTT..............................................................",
  "............................................................................................",
  "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
  "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
  "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
}

local GLYPH = { F = "█", T = "▀", B = "▄", ["."] = "·" }

-- BASE[r][c] = the land/ocean glyph (no marker). Built once at load from the
-- static codes above — cheap (ASCII byte indexing) — then every render only
-- overlays the marker row/column, memoised on the marker cell + blink state.
local BASE = {}
for r = 1, ROWS do
  local enc = BASE_ENC[r] or ""
  local row = {}
  for c = 1, COLS do
    row[c] = GLYPH[string.sub(enc, c, c)] or "·"
  end
  BASE[r] = row
end

local mapCache = { key = nil, text = "" }

local function worldMap(lat, lon, active)
  local mrow, mcol = -1, -1
  if active and lat and lon then
    local sub = math.floor((90 - lat) / 180 * (SUBROWS - 1) + 0.5)
    mrow = math.floor(sub / 2) + 1
    mcol = math.floor((lon + 180) / 360 * (COLS - 1) + 0.5) + 1
  end

  local key = mrow .. ":" .. mcol .. ":" .. (blinkOn and 1 or 0)
  if mapCache.key == key then return mapCache.text end

  local lines = {}
  for r = 1, ROWS do
    local br = BASE[r]
    if mcol < 1 then
      lines[r] = table.concat(br)
    else
      local markerRow = r == mrow
      local cells = {}
      for c = 1, COLS do
        local ch = br[c]
        if markerRow and c == mcol then
          ch = blinkOn and "●" or "○"
        elseif ch == "·" and markerRow then
          ch = "─"
        elseif ch == "·" and c == mcol then
          ch = "│"
        end
        cells[c] = ch
      end
      lines[r] = table.concat(cells)
    end
  end

  mapCache.key = key
  mapCache.text = table.concat(lines, "\n")
  return mapCache.text
end

-- ── helpers ──────────────────────────────────────────────────────────────

local function arr(...)
  local n = select("#", ...)
  local t = {}
  for i = 1, n do
    local v = select(i, ...)
    if v ~= nil then t[#t + 1] = v end
  end
  return t
end

local function cmd(t)
  noctalia.state.set("mullvad.cmd", t)
end

local function stateRole()
  if status.state == "connected" then return "primary" end
  if status.state == "connecting" or status.state == "disconnecting" then return "tertiary" end
  if status.lockedDown or not status.available then return "error" end
  return "outline"
end

local function stateText()
  if not status.available then return "DAEMON UNREACHABLE" end
  if status.state == "connected" then return "CONNECTED" end
  if status.state == "connecting" then return "CONNECTING…" end
  if status.state == "disconnecting" then return "DISCONNECTING…" end
  if status.lockedDown then return "BLOCKED (lockdown)" end
  return "DISCONNECTED"
end

local function mapCoords()
  if status.hasFix then return status.lat, status.lon end
  local cc = coords[status.countryCode or ""]
  if cc then return cc.lat, cc.lon end
  return nil, nil
end

-- ── location list ────────────────────────────────────────────────────────

local listCache = { key = nil, nodes = nil }

local function expandedKey()
  local t = {}
  for k, v in pairs(expanded) do
    if v then t[#t + 1] = k end
  end
  for k, v in pairs(searchExpanded) do
    t[#t + 1] = (v and "+" or "-") .. k
  end
  table.sort(t)
  return table.concat(t, ",")
end

local function buildLocationList()
  local q = string.lower(noctalia.string.trim(query))
  local rows = {}

  if not status.loggedIn then
    rows[#rows + 1] = ui.label({
      text = "Not logged in — run:  mullvad account login <number>",
      color = "on_surface_variant", fontSize = 11,
    })
    return rows
  end

  for _, c in ipairs(relays) do
    local cMatch = q == "" or string.find(string.lower(c.name), q, 1, true) ~= nil
      or string.sub(c.code, 1, #q) == q
    local hits = {}
    for _, ct in ipairs(c.cities) do
      if cMatch or string.find(string.lower(ct.name), q, 1, true) ~= nil
        or string.sub(ct.code, 1, #q) == q then
        hits[#hits + 1] = ct
      end
    end
    if cMatch or #hits > 0 then
      local open = searchExpanded[c.code]
      if open == nil then
        open = expanded[c.code] == true or (q ~= "" and not cMatch)
      end
      local isSel = selected.country == c.code and not selected.city

      rows[#rows + 1] = ui.row({
        key = "c-" .. c.code, gap = 6, align = "center",
        paddingV = 4, paddingH = 6, radius = 6,
        fill = isSel and "primary/0.16" or nil,
        onClick = function() cmd({ op = "setLocation", country = c.code }) end,
      }, arr(
        ui.button({
          glyph = open and "chevron-down" or "chevron-right",
          variant = "ghost",
          onClick = function()
            if q == "" then
              expanded[c.code] = not open
            else
              searchExpanded[c.code] = not open
            end
            scheduleRender()
          end,
        }),
        ui.label({ text = c.name .. "  " .. string.upper(c.code), flexGrow = 1, fontSize = 12 }),
        ui.label({
          text = #c.cities .. (#c.cities == 1 and " city" or " cities"),
          color = "on_surface_variant", fontSize = 9,
        })
      ))

      if open then
        for _, ct in ipairs(hits) do
          local citySel = selected.country == c.code and selected.city == ct.code
          rows[#rows + 1] = ui.row({
            key = "ct-" .. c.code .. "-" .. ct.code, gap = 6, align = "center",
            paddingV = 3, paddingH = 18, radius = 6,
            fill = citySel and "primary/0.16" or "surface_variant/0.25",
            onClick = function()
              cmd({ op = "setLocation", country = c.code, city = ct.code })
            end,
          }, arr(
            ui.label({ text = ct.name, flexGrow = 1, fontSize = 11 }),
            ui.label({ text = (ct.servers or 0) .. " srv", color = "on_surface_variant", fontSize = 9 })
          ))
        end
      end
    end
  end
  return rows
end

local function locationList()
  local key = table.concat({
    query, tostring(relays), tostring(#relays),
    selected.country or "", selected.city or "",
    tostring(status.loggedIn), expandedKey(),
  }, "|")
  if listCache.key == key then return listCache.nodes end
  listCache.key = key
  listCache.nodes = buildLocationList()
  return listCache.nodes
end

-- ── render ───────────────────────────────────────────────────────────────

function render()
  local active = status.state == "connected" or status.state == "connecting"
  local showMap = noctalia.getConfig("show_map") ~= false
  local mlat, mlon = mapCoords()

  local caption
  if not status.available then
    caption = "mullvad daemon not reachable"
  elseif status.state == "connected" then
    caption = "@ exit — " .. ((status.city and status.city .. ", ") or "") .. (status.country or "?")
      .. (status.relay and ("  [" .. status.relay .. "]") or "")
  elseif status.state == "connecting" then
    caption = "connecting…"
  elseif status.lockedDown then
    caption = "blocked — network is locked down"
  else
    caption = "not connected — real location"
  end

  panel.render(ui.column({ flexGrow = 1, gap = 8, padding = 4, align = "stretch" }, arr(
    -- header
    ui.row({ align = "center", justify = "space_between" }, {
      ui.row({ gap = 6, align = "center" }, {
        ui.glyph({ name = "shield-check", color = stateRole() }),
        ui.label({ text = "Mullvad VPN", fontSize = 14, fontWeight = "bold" }),
      }),
      ui.button({ glyph = "close", variant = "ghost", onClick = function() panel.close() end }),
    }),

    -- status card
    ui.column({
      gap = 2, padding = 10, radius = 8,
      fill = "surface_variant/0.35", border = stateRole(), borderWidth = 1,
    }, arr(
      ui.label({ text = stateText(), fontWeight = "bold", color = stateRole(), fontFamily = "monospace", fontSize = 12 }),
      status.state == "connected" and ui.label({
        text = ((status.city and status.city .. ", ") or "") .. (status.country or ""),
        fontSize = 11,
      }) or nil,
      ui.label({
        text = ((status.state == "connected" and status.relay) and (status.relay .. "   ") or "")
          .. (status.ipv4 or ""),
        color = "on_surface_variant", fontSize = 10, fontFamily = "monospace",
      }),
      (status.error and status.error ~= "") and ui.label({
        text = status.error, color = "error", fontSize = 9, fontFamily = "monospace",
      }) or nil
    )),

    -- primary actions
    ui.row({ gap = 8 }, {
      ui.button({
        text = active and "Disconnect" or "Connect",
        variant = active and "secondary" or "primary",
        flexGrow = 1,
        onClick = function() cmd({ op = active and "disconnect" or "connect" }) end,
      }),
      ui.button({
        text = "Reconnect", variant = "ghost",
        onClick = function()
          if status.state == "connected" then cmd({ op = "reconnect" }) end
        end,
      }),
    }),

    -- map
    showMap and ui.column({
      gap = 4, padding = 8, radius = 8, fill = "surface_variant/0.3", align = "stretch",
    }, {
      ui.label({
        text = worldMap(mlat, mlon, status.state == "connected"),
        fontFamily = "monospace", fontSize = 7, color = "primary",
        maxLines = ROWS, textAlign = "center",
      }),
      ui.label({
        text = caption, color = "on_surface_variant", fontSize = 9, textAlign = "center",
      }),
    }) or nil,

    -- selected location
    ui.row({ align = "center", justify = "space_between" }, {
      ui.label({ text = "Location", color = "on_surface_variant", fontSize = 10 }),
      ui.label({ text = selected.label or "Automatic", fontFamily = "monospace", fontSize = 10 }),
    }),

    -- search + list
    ui.input({
      key = "search", value = query, placeholder = "Search country or city…",
      enabled = status.loggedIn ~= false,
      onChange = function(v)
        if v == query then return end
        query = v
        searchExpanded = {}
        scheduleRender()
      end,
    }),
    ui.scroll({ flexGrow = 1, gap = 2, align = "stretch", minHeight = 210 }, locationList()),

    -- toggles
    ui.column({ gap = 2 }, {
      ui.row({ align = "center", justify = "space_between" }, {
        ui.label({ text = "Auto-connect on launch", fontSize = 12 }),
        ui.toggle({
          checked = settings.autoConnect == true,
          onChange = function(v) cmd({ op = "autoConnect", value = v == "true" }) end,
        }),
      }),
      ui.row({ align = "center", justify = "space_between" }, {
        ui.label({ text = "Lockdown mode (kill switch)", fontSize = 12 }),
        ui.toggle({
          checked = settings.lockdownMode == true,
          onChange = function(v) cmd({ op = "lockdownMode", value = v == "true" }) end,
        }),
      }),
      ui.row({ align = "center", justify = "space_between" }, {
        ui.label({ text = "Local network sharing", fontSize = 12 }),
        ui.toggle({
          checked = settings.lanSharing == true,
          onChange = function(v) cmd({ op = "lanSharing", value = v == "true" }) end,
        }),
      }),
    }),

    -- footer
    ui.row({ align = "center", justify = "space_between" }, {
      ui.label({
        text = busy and "working…" or (status.updated and ("updated " .. status.updated) or ""),
        color = busy and "tertiary" or "on_surface_variant", fontSize = 9, fontFamily = "monospace",
      }),
      ui.button({ text = "↻ refresh", variant = "ghost", onClick = function() cmd({ op = "refresh" }) end }),
    })
  )))
end

-- ── lifecycle ────────────────────────────────────────────────────────────

local function pull()
  status = noctalia.state.get("mullvad.status") or {}
  relays = noctalia.state.get("mullvad.relays") or {}
  coords = noctalia.state.get("mullvad.coords") or {}
  selected = noctalia.state.get("mullvad.selected") or { label = "Automatic" }
  settings = noctalia.state.get("mullvad.settings") or {}
  busy = noctalia.state.get("mullvad.busy") == true
end

function onOpen(_context)
  pull()
  query = ""
  expanded = {}
  searchExpanded = {}
  pendingRender = false
  lastRenderMs = noctalia.nowMs()
  panel.setNeedsFrameTick(true)  -- drives the throttled render + marker blink
  cmd({ op = "refresh" })
  render()
end

function onFrameTick(dt)
  blinkAccum += dt
  if status.state == "connected" and blinkAccum >= 700 then
    blinkAccum = 0
    blinkOn = not blinkOn
    pendingRender = true
  end
  if pendingRender then
    local now = noctalia.nowMs()
    if now - lastRenderMs >= 80 then
      pendingRender = false
      lastRenderMs = now
      render()
    end
  end
end

for _, key in ipairs({
  "mullvad.status", "mullvad.relays", "mullvad.coords",
  "mullvad.selected", "mullvad.settings", "mullvad.busy",
}) do
  noctalia.state.watch(key, function()
    pull()
    scheduleRender()
  end)
end
