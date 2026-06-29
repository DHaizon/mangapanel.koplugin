--[[
    MangaPanel: Plugin KoReader para leer cómics panel a panel.

    Detección de paneles (por orden de prioridad):
      1. getPanelFromPage() — el mismo método que usa el "panel zoom" nativo de
         KoReader al mantener presionado. Muestrea una grilla de posiciones para
         descubrir todos los rects únicos que mupdf tiene en la página.
      2. PanelDetector — proyección de brillo como fallback (e.g. CBR sin mupdf).

    Renderizado:
      1. drawPagePart() — renderiza solo el rect del panel (sin BB de página completa),
         igual que hace el ImageViewer nativo tras un long-press.
      2. Crop desde page_bb — fallback cuando drawPagePart no está disponible.

    Gestos en modo panel:
      Tap mitad derecha   → panel siguiente
      Tap mitad izquierda → panel anterior
      Swipe arriba/abajo  → salir del modo panel

    Menú: Lector → Manga Panel Reader
--]]

local Blitbuffer     = require("ffi/blitbuffer")
local Device         = require("device")
local Event          = require("ui/event")
local Geom           = require("ui/geometry")
local GestureRange   = require("ui/gesturerange")
local InfoMessage    = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen         = Device.screen
local UIManager      = require("ui/uimanager")
local logger         = require("logger")
local _              = require("gettext")
local Dispatcher     = require("dispatcher")

local PanelDetector  = require("panel_detector")

local EXIT_BTN_H = 64

-- ─────────────────────────────────────────────────────────────────────────────
-- PanelViewWidget
-- ─────────────────────────────────────────────────────────────────────────────

local PanelViewWidget = InputContainer:extend{
    panels         = nil,
    -- En modo fallback, el widget recibe una COPIA propia del page_bb
    -- (no una closure al page_bb del plugin). Así el ownership es claro:
    -- el widget crea su BB, el widget lo libera. El plugin no interfiere.
    page_bb        = nil,
    -- En modo nativo, función para renderizar directamente desde mupdf
    draw_page_part = nil,
    pageno         = nil,
    current        = 1,
    rtl            = false,
    on_next_page   = nil,
    on_prev_page   = nil,
    on_exit        = nil,
    display_bb     = nil,
}

function PanelViewWidget:init()
    self.dimen = Screen:getSize()
    local sw = Screen:getWidth()
    local sh = Screen:getHeight()

    self.ges_events = {
        TapExit = {
            GestureRange:new{
                ges   = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = EXIT_BTN_H },
            }
        },
        TapNextSide = {
            GestureRange:new{
                ges   = "tap",
                range = Geom:new{
                    x = math.floor(sw / 2),
                    y = EXIT_BTN_H,
                    w = math.floor(sw / 2),
                    h = sh - EXIT_BTN_H,
                },
            }
        },
        TapPrevSide = {
            GestureRange:new{
                ges   = "tap",
                range = Geom:new{
                    x = 0,
                    y = EXIT_BTN_H,
                    w = math.floor(sw / 2),
                    h = sh - EXIT_BTN_H,
                },
            }
        },
        SwipeExit = {
            GestureRange:new{
                ges       = "swipe",
                range     = Geom:new{ x = 0, y = 0, w = sw, h = sh },
                direction = "north",
            }
        },
        SwipeExitDown = {
            GestureRange:new{
                ges       = "swipe",
                range     = Geom:new{ x = 0, y = 0, w = sw, h = sh },
                direction = "south",
            }
        },
    }

    self:renderCurrentPanel()
end

function PanelViewWidget:onTapExit()       self:exit();      return true end
function PanelViewWidget:onTapNextSide()  self:nextPanel(); return true end
function PanelViewWidget:onTapPrevSide()  self:prevPanel(); return true end
function PanelViewWidget:onSwipeExit()     self:exit();     return true end
function PanelViewWidget:onSwipeExitDown() self:exit();     return true end

function PanelViewWidget:nextPanel()
    if self._closing or self._locked then return end
    
    -- Bloquear temporalmente la entrada
    self._locked = true
    UIManager:scheduleIn(0.25, function() 
        if not self._closed then self._locked = false end 
    end)

    if self.current < #self.panels then
        self.current = self.current + 1
        self:renderCurrentPanel()
    else
        self._closing = true
        UIManager:close(self)
        if self.on_next_page then self.on_next_page() end
    end
end

function PanelViewWidget:prevPanel()
    if self._closing or self._locked then return end
    
    -- Bloquear temporalmente la entrada
    self._locked = true
    UIManager:scheduleIn(0.25, function() 
        if not self._closed then self._locked = false end 
    end)

    if self.current > 1 then
        self.current = self.current - 1
        self:renderCurrentPanel()
    else
        self._closing = true
        UIManager:close(self)
        if self.on_prev_page then self.on_prev_page() end
    end
end

function PanelViewWidget:exit()
    if self._closing then return end
    self._closing = true
    UIManager:close(self)
    if self.on_exit then self.on_exit() end
end

function PanelViewWidget:_getPanelBB()
    local panel = self.panels[self.current]

    -- Modo nativo: drawPagePart renderiza directamente desde mupdf
    if self.draw_page_part and panel.native_rect then
        local ok, image, _rotate = pcall(function()
            return self.draw_page_part(self.pageno, panel.native_rect, 0)
        end)
        if ok and image then
            logger.dbg("MangaPanel: panel via drawPagePart OK")
            return image, false  -- caller debe liberar
        end
        logger.warn("MangaPanel: drawPagePart fallo, usando fallback de crop")
    end

    -- Modo fallback: crop desde page_bb que es propiedad del widget
    local pbb = self.page_bb
    if pbb then
        local p = panel
        if not p.x then
            logger.warn("MangaPanel: panel sin coords de pantalla")
            return nil, false
        end
        local crop = Blitbuffer.new(p.w, p.h, pbb:getType())
        crop:blitFrom(pbb, 0, 0, p.x, p.y, p.w, p.h)
        return crop, true  -- caller debe liberar
    end

    return nil, false
end

local function drawExitButton(bb, sw)
    local btn_w = 96
    local btn_h = EXIT_BTN_H - 20
    local btn_x = math.floor((sw - btn_w) / 2)
    local btn_y = 10

    bb:paintRect(btn_x, btn_y, btn_w, btn_h, Blitbuffer.COLOR_BLACK)

    local cx = btn_x + math.floor(btn_w / 2)
    local cy = btn_y + math.floor(btn_h / 2)
    for i = -6, 6 do
        bb:paintRect(cx + i - 1, cy + i - 1, 3, 3, Blitbuffer.COLOR_WHITE)
        bb:paintRect(cx + i - 1, cy - i - 1, 3, 3, Blitbuffer.COLOR_WHITE)
    end
end

function PanelViewWidget:_buildDisplayBB(index, target_bb)
    local sw = Screen:getWidth()
    local sh = Screen:getHeight()

    local saved = self.current
    self.current = index
    local panel_bb, should_free = self:_getPanelBB()
    self.current = saved

    if not panel_bb then return nil end

    local pw = panel_bb:getWidth()
    local ph = panel_bb:getHeight()
    local scale = math.min(sw / pw, sh / ph)
    local sc_w  = math.max(1, math.floor(pw * scale))
    local sc_h  = math.max(1, math.floor(ph * scale))

    -- Reusar target_bb si se proporcionó (evita alloc/free en cada panel).
    -- Solo alloquer si no hay buffer disponible o el tipo cambió.
    local dbb
    local bb_type = panel_bb:getType()
    if target_bb and target_bb:getType() == bb_type then
        dbb = target_bb
    else
        if target_bb then target_bb:free() end
        dbb = Blitbuffer.new(sw, sh, bb_type)
    end

    -- Detectar blitFromWithScale una sola vez y cachearla en la clase.
    -- No se puede hacer `if dbb.blitFromWithScale then` sobre cdata FFI porque
    -- acceder a un campo inexistente en un struct FFI lanza error inmediatamente.
    -- Usamos pcall para detectarlo de forma segura la primera vez.
    if PanelViewWidget._has_blit_scale == nil then
        local ok = pcall(function()
            local _ = dbb.blitFromWithScale
        end)
        PanelViewWidget._has_blit_scale = ok
        logger.dbg("MangaPanel: blitFromWithScale disponible: " .. tostring(ok))
    end

    dbb:fill(Blitbuffer.COLOR_WHITE)
    local ox = math.floor((sw - sc_w) / 2)
    local oy = math.floor((sh - sc_h) / 2)
    if PanelViewWidget._has_blit_scale then
        -- API moderna: escala y copia en un solo paso, sin BB temporal.
        dbb:blitFromWithScale(panel_bb, ox, oy, 0, 0,
                              panel_bb:getWidth(), panel_bb:getHeight(),
                              sc_w, sc_h)
        if should_free then panel_bb:free() end
    else
        -- Fallback (tu version de KoReader): escala primero, luego blit.
        local scaled = panel_bb:scale(sc_w, sc_h)
        if should_free then panel_bb:free() end
        dbb:blitFrom(scaled, ox, oy, 0, 0, sc_w, sc_h)
        scaled:free()
    end

    drawExitButton(dbb, sw)
    return dbb
end

function PanelViewWidget:renderCurrentPanel()
    -- _session_id cancela cualquier prefetch asíncrono de sesiones anteriores.
    -- Cada llamada a renderCurrentPanel inicia una nueva sesión.
    self._session_id = (self._session_id or 0) + 1
    local sid = self._session_id

    -- Usar prefetch si el índice coincide exactamente.
    -- El prefetched_bb pasa a ser display_bb; liberamos el display_bb anterior.
    if self.prefetched_index == self.current and self.prefetched_bb then
        if self.display_bb then
            -- Reusar display_bb como buffer de prefetch del siguiente panel.
            -- (se lo pasamos a _buildDisplayBB más abajo).
            self._reuse_bb    = self.display_bb
        end
        self.display_bb       = self.prefetched_bb
        self.prefetched_bb    = nil
        self.prefetched_index = nil
    else
        -- Descartar prefetch obsoleto, recuperar display_bb como buffer reutilizable.
        if self.prefetched_bb then
            self.prefetched_bb:free()
            self.prefetched_bb    = nil
            self.prefetched_index = nil
        end
        -- Construir panel actual. Pasamos display_bb para que lo reutilice
        -- si el tipo de buffer coincide (evita alloc en cada avance de panel).
        local reuse = self.display_bb
        self.display_bb = nil  -- evitar double-free si _buildDisplayBB falla
        self.display_bb = self:_buildDisplayBB(self.current, reuse)
        -- Si _buildDisplayBB devolvió el mismo buffer, reuse ya no es válido.
        -- Si devolvió uno nuevo, reuse fue liberado dentro de _buildDisplayBB.
    end

    if not self.display_bb then
        logger.warn("MangaPanel: no se pudo obtener BB del panel " .. self.current)
        UIManager:setDirty(self, "full")
        return
    end

    -- Prefetch del panel siguiente.
    -- Panel 1→2 (arranque): lo hacemos de forma SÍNCRONA si el panel ya está
    -- en memoria nativa (drawPagePart) para que el segundo tap sea instantáneo.
    -- Para el fallback (page_bb crop) también es barato, así que lo hacemos sync.
    -- Solo diferimos a async cuando sería la tercera imagen o más (self.current > 1)
    -- y ya tenemos display_bb listo para pintar.
    local next_idx = self.current + 1
    if next_idx <= #self.panels then
        local reuse_for_next = self._reuse_bb
        self._reuse_bb = nil

        if self.current == 1 then
            -- Primer panel: prefetch del segundo en el mismo tick para que
            -- el primer tap sea inmediato. El render actual ya está en display_bb.
            if self.prefetched_bb then
                self.prefetched_bb:free()
            end
            local nbb = self:_buildDisplayBB(next_idx, reuse_for_next)
            if not self._closed and self._session_id == sid then
                self.prefetched_bb    = nbb
                self.prefetched_index = next_idx
            else
                if nbb then nbb:free() end
                if reuse_for_next and nbb ~= reuse_for_next then
                    reuse_for_next:free()
                end
            end
        else
            -- Paneles siguientes: diferir al próximo tick para no bloquear el paint.
            local self_ref = self
            UIManager:scheduleIn(0, function()
                -- Cancelar si el widget fue cerrado o se inició otra sesión
                if self_ref._closed then
                    if reuse_for_next then reuse_for_next:free() end
                    return
                end
                if self_ref._session_id ~= sid then
                    if reuse_for_next then reuse_for_next:free() end
                    return
                end
                if self_ref.prefetched_index == next_idx then
                    if reuse_for_next then reuse_for_next:free() end
                    return
                end
                -- Limpiar prefetch anterior si existe
                if self_ref.prefetched_bb then
                    self_ref.prefetched_bb:free()
                    self_ref.prefetched_bb    = nil
                    self_ref.prefetched_index = nil
                end
                local nbb = self_ref:_buildDisplayBB(next_idx, reuse_for_next)
                -- Verificar de nuevo antes de guardar
                if self_ref._closed or self_ref._session_id ~= sid then
                    if nbb then nbb:free() end
                    return
                end
                if nbb then
                    self_ref.prefetched_bb    = nbb
                    self_ref.prefetched_index = next_idx
                end
            end)
        end
    else
        -- No hay panel siguiente; liberar buffer reutilizable sobrante.
        if self._reuse_bb then
            self._reuse_bb:free()
            self._reuse_bb = nil
        end
    end

    UIManager:setDirty(self, "full")
end

function PanelViewWidget:paintTo(bb, x, y)
    if self.display_bb then
        bb:blitFrom(
            self.display_bb, x, y,
            0, 0,
            self.display_bb:getWidth(),
            self.display_bb:getHeight()
        )
    end
end

function PanelViewWidget:onCloseWidget()
    -- Marcar como cerrado ANTES de liberar cualquier BB.
    -- Así cualquier prefetch asíncrono en cola verá _closed=true y abortará.
    self._closed  = true
    self._closing = true

    if self.display_bb then
        self.display_bb:free()
        self.display_bb = nil
    end
    if self.prefetched_bb then
        self.prefetched_bb:free()
        self.prefetched_bb    = nil
        self.prefetched_index = nil
    end
    if self._reuse_bb then
        self._reuse_bb:free()
        self._reuse_bb = nil
    end
    -- page_bb es propiedad del widget (copia independiente del plugin).
    -- Lo liberamos aquí de forma segura porque ningún prefetch puede
    -- acceder a él después de _closed = true.
    if self.page_bb then
        self.page_bb:free()
        self.page_bb = nil
    end
    collectgarbage("collect")
end

-- ─────────────────────────────────────────────────────────────────────────────
-- Plugin principal
-- ─────────────────────────────────────────────────────────────────────────────

local ReaderMangaPanel = InputContainer:extend{
    name           = "mangapanel",
    rtl            = true,
    active_widget  = nil,
    current_pageno = nil,
    panel_cache    = nil,
}

function ReaderMangaPanel:onDispatcherRegisterActions()
    Dispatcher:registerAction("start_manga_panel", {
        category = "none",
        event    = "StartMangaPanel",
        title    = _("Manga Panel Reader"),
        desc     = _("Activar modo panel"),
        general  = true,
    })
end

function ReaderMangaPanel:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function ReaderMangaPanel:onStartMangaPanel()
    self:startPanelMode()
    return true
end

function ReaderMangaPanel:addToMainMenu(menu_items)
    menu_items.manga_panel_reader = {
        text = _("Manga Panel Reader"),
        sub_item_table = {
            {
                text_func = function()
                    return not self.rtl
                        and _("Direccion: LTR (Manhwa/Comics)  [activo]")
                        or  _("Direccion: LTR (Manhwa/Comics)")
                end,
                checked_func = function() return not self.rtl end,
                callback = function()
                    self.rtl = false
                    self:saveSettings()
                end,
            },
            {
                text_func = function()
                    return self.rtl
                        and _("Direccion: RTL (Manga japones)  [activo]")
                        or  _("Direccion: RTL (Manga japones)")
                end,
                checked_func = function() return self.rtl end,
                callback = function()
                    self.rtl = true
                    self:saveSettings()
                end,
            },
            {
                text = _("Leer pagina actual en modo panel"),
                callback = function()
                    self:startPanelMode()
                end,
            },
        },
    }
end

function ReaderMangaPanel:onReadSettings(config)
    local v = config:readSetting("mangapanel_rtl")
    self.rtl = (v == nil) and true or v
end

function ReaderMangaPanel:onSaveSettings()
    self:saveSettings()
end

function ReaderMangaPanel:saveSettings()
    if self.ui and self.ui.doc_settings then
        self.ui.doc_settings:saveSetting("mangapanel_rtl", self.rtl)
    end
end

function ReaderMangaPanel:_getCurrentPageno()
    if self.ui.document.getCurrentPage then
        local ok, p = pcall(function()
            return self.ui.document:getCurrentPage()
        end)
        if ok and p then return p end
    end
    if self.ui.view and self.ui.view.state then
        return self.ui.view.state.page
    end
    return nil
end

function ReaderMangaPanel:_getNativePanels(pageno, page_dims, zoom)
    if not self.ui.document.getPanelFromPage then
        logger.dbg("MangaPanel: getPanelFromPage no disponible")
        return nil
    end

    local GRID = 6
    local pw   = page_dims.w
    local ph   = page_dims.h
    local seen   = {}
    local panels = {}

    for row = 1, GRID do
        for col = 1, GRID do
            local pos = {
                page = pageno,
                x    = math.floor(pw * col / (GRID + 1)),
                y    = math.floor(ph * row / (GRID + 1)),
            }
            local ok, rect = pcall(function()
                return self.ui.document:getPanelFromPage(pageno, pos)
            end)
            if ok and rect then
                local x0, y0, x1, y1
                if rect.x0 ~= nil then
                    x0, y0, x1, y1 = rect.x0, rect.y0, rect.x1, rect.y1
                elseif rect.x ~= nil and rect.w ~= nil then
                    x0, y0 = rect.x, rect.y
                    x1, y1 = rect.x + rect.w, rect.y + rect.h
                else
                    logger.dbg("MangaPanel: rect formato desconocido")
                end
                if x0 then
                    local key = string.format("%.0f,%.0f,%.0f,%.0f", x0, y0, x1, y1)
                    if not seen[key] then
                        seen[key] = true
                        table.insert(panels, {
                            native_rect = rect,
                            x = math.max(0, math.floor(x0 * zoom)),
                            y = math.max(0, math.floor(y0 * zoom)),
                            w = math.max(1, math.floor((x1 - x0) * zoom)),
                            h = math.max(1, math.floor((y1 - y0) * zoom)),
                        })
                    end
                end
            end
        end
    end

    if #panels < 1 then return nil end

    logger.dbg("MangaPanel: " .. #panels .. " paneles nativos")
    local row_thr = math.floor(Screen:getHeight() * 0.05)
    local rtl     = self.rtl
    table.sort(panels, function(a, b)
        if math.abs(a.y - b.y) > row_thr then return a.y < b.y end
        if rtl then return a.x > b.x else return a.x < b.x end
    end)
    return panels
end

function ReaderMangaPanel:_getFallbackPanels(pageno, page_dims, zoom)
    local ok, tile = pcall(function()
        return self.ui.document:renderPage(pageno, nil, zoom, 0, 1.0, 0)
    end)
    if not ok or not tile or not tile.bb then
        logger.warn("MangaPanel: renderPage fallo: " .. tostring(tile))
        return nil, nil
    end

    local src = tile.bb
    local bb = Blitbuffer.new(src:getWidth(), src:getHeight(), src:getType())
    bb:blitFrom(src, 0, 0, 0, 0, src:getWidth(), src:getHeight())
    if tile.free then tile:free() end

    local panels = PanelDetector:detect(bb, self.rtl)
    return panels, bb
end

function ReaderMangaPanel:_detectPagePanels(pageno)
    local page_dims = self.ui.document:getNativePageDimensions(pageno)
    if not page_dims then return nil end

    local sw   = Screen:getWidth()
    local sh   = Screen:getHeight()
    local zoom = math.min(sw / page_dims.w, sh / page_dims.h)

    local native = self:_getNativePanels(pageno, page_dims, zoom)
    if native and #native > 0 then
        return { panels = native, use_native = true, page_bb = nil }
    end

    local panels, bb = self:_getFallbackPanels(pageno, page_dims, zoom)
    if panels and #panels > 0 then
        return { panels = panels, use_native = false, page_bb = bb }
    end

    if bb then bb:free() end
    return nil
end

function ReaderMangaPanel:_prefetchPage(pageno)
    if not pageno or pageno < 1 then return end
    local ok_total, total = pcall(function()
        return self.ui.document:getPageCount()
    end)
    if not ok_total or pageno > total then return end
    if self.panel_cache and self.panel_cache[pageno] then return end

    UIManager:scheduleIn(0, function()
        if self.current_pageno and math.abs(pageno - self.current_pageno) > 1 then
            return
        end
        logger.dbg("MangaPanel: prefetch página " .. pageno)
        local result = self:_detectPagePanels(pageno)
        if result then
            if not self.panel_cache then self.panel_cache = {} end
            self.panel_cache[pageno] = result
            logger.dbg("MangaPanel: prefetch OK pág " .. pageno
                .. " → " .. #result.panels .. " paneles")
        end
    end)
end

function ReaderMangaPanel:_evictCache(current_pageno)
    if not self.panel_cache then return end
    for pn, entry in pairs(self.panel_cache) do
        if math.abs(pn - current_pageno) > 1 then
            if entry.page_bb then entry.page_bb:free() end
            self.panel_cache[pn] = nil
            logger.dbg("MangaPanel: caché eviccionado pág " .. pn)
        end
    end
end

function ReaderMangaPanel:startPanelMode()
    local doc_type = self.ui.document.file
    if not doc_type or not (
        doc_type:match("%.cbz$") or
        doc_type:match("%.cbr$") or
        doc_type:match("%.zip$") or
        doc_type:match("%.jpg$") or
        doc_type:match("%.png$")
    ) then
        UIManager:show(InfoMessage:new{
            text = _("Manga Panel Reader funciona con archivos CBZ/CBR/ZIP/imagen."),
        })
        return
    end

    local msg = InfoMessage:new{ text = _("Detectando paneles...") }
    self._detecting_msg = msg
    UIManager:show(msg)

    UIManager:scheduleIn(0.1, function()
        self:_doStartPanelMode(false)
    end)
end

-- start_at_end: si true, abre el widget en el último panel (al retroceder página)
function ReaderMangaPanel:_doStartPanelMode(start_at_end)
    -- La página actual la lee SIEMPRE de KoReader, que ya procesó el GotoViewRel.
    local pageno = self:_getCurrentPageno()
    if not pageno then
        if self._detecting_msg then
            UIManager:close(self._detecting_msg)
            self._detecting_msg = nil
        end
        UIManager:show(InfoMessage:new{
            text = _("Error: no se pudo determinar la pagina actual."),
        })
        return
    end
    self.current_pageno = pageno
    self:_evictCache(pageno)

    local panels, use_native, page_bb_for_widget
    local cached = self.panel_cache and self.panel_cache[pageno]
    if cached then
        panels    = cached.panels
        use_native = cached.use_native
        -- Tomar el page_bb del caché: el widget tomará ownership
        page_bb_for_widget  = cached.page_bb
        cached.page_bb      = nil  -- evitar double-free al evictar
        self.panel_cache[pageno] = nil
        logger.dbg("MangaPanel: usando caché pág " .. pageno
            .. " → " .. #panels .. " paneles")
    else
        local page_dims = self.ui.document:getNativePageDimensions(pageno)
        if not page_dims then
            if self._detecting_msg then
                UIManager:close(self._detecting_msg)
                self._detecting_msg = nil
            end
            UIManager:show(InfoMessage:new{
                text = _("Error al obtener dimensiones de pagina."),
            })
            return
        end

        local sw   = math.floor(Screen:getWidth())
        local sh   = math.floor(Screen:getHeight())
        local zoom = math.min(sw / page_dims.w, sh / page_dims.h)
        logger.dbg(string.format(
            "MangaPanel: pag %d dims (%.0f x %.0f) zoom=%.3f",
            pageno, page_dims.w, page_dims.h, zoom
        ))

        local native = self:_getNativePanels(pageno, page_dims, zoom)
        if native and #native > 0 then
            panels     = native
            use_native = true
            logger.dbg("MangaPanel: deteccion nativa OK → " .. #panels .. " paneles")
        else
            local fallback_bb
            panels, fallback_bb = self:_getFallbackPanels(pageno, page_dims, zoom)
            -- fallback_bb se entregará al widget, que toma ownership
            page_bb_for_widget = fallback_bb
            use_native = false
            logger.dbg("MangaPanel: fallback → " .. (panels and #panels or 0) .. " paneles")
        end
    end

    if not panels or #panels == 0 then
        if self._detecting_msg then
            UIManager:close(self._detecting_msg)
            self._detecting_msg = nil
        end
        UIManager:show(InfoMessage:new{
            text = _("No se detectaron paneles en esta pagina."),
        })
        if page_bb_for_widget then page_bb_for_widget:free() end
        self.ui:handleEvent(Event:new("GotoPage", self.current_pageno))
        return
    end

    -- Prefetch de páginas vecinas en background
    self:_prefetchPage(pageno + 1)
    self:_prefetchPage(pageno - 1)

    local start_idx = start_at_end and #panels or 1

    -- Pre-construir el BB del panel adyacente al inicial mientras el mensaje
    -- "Detectando paneles..." todavía está visible en pantalla. Ese tiempo
    -- (el scheduleIn(0.1) de startPanelMode) es suficiente para hacer el
    -- scale+blit del siguiente panel, de modo que cuando el widget aparece
    -- el prefetch ya está listo y el primer tap es instantáneo.
    local prefetch_target = nil
    if start_idx == 1 and #panels >= 2 then
        prefetch_target = 2
    elseif start_idx == #panels and #panels >= 2 then
        prefetch_target = #panels - 1
    end

    local initial_prefetch_bb    = nil
    local initial_prefetch_index = nil
    if prefetch_target then
        -- Creamos una tabla mínima con los campos que _buildDisplayBB necesita
        -- (panels, page_bb, draw_page_part, current) sin instanciar el widget completo.
        local draw_fn = use_native and function(pn, rect, rot)
            return self.ui.document:drawPagePart(pn, rect, rot)
        end or nil
        local tmp = {
            panels         = panels,
            page_bb        = page_bb_for_widget,
            draw_page_part = draw_fn,
            current        = prefetch_target,
        }
        local ok, bb = pcall(PanelViewWidget._buildDisplayBB, tmp, prefetch_target, nil)
        if ok and bb then
            initial_prefetch_bb    = bb
            initial_prefetch_index = prefetch_target
            logger.dbg("MangaPanel: pre-built panel " .. prefetch_target .. " listo")
        else
            logger.warn("MangaPanel: pre-build falló: " .. tostring(bb))
        end
    end

    -- El widget recibe page_bb directamente y toma OWNERSHIP completo.
    -- No hay closure compartida con el plugin: elimina la race condition
    -- entre el prefetch asíncrono del widget y la liberación del plugin.
    local widget = PanelViewWidget:new{
        panels           = panels,
        pageno           = pageno,
        page_bb          = use_native and nil or page_bb_for_widget,
        draw_page_part   = use_native and function(pn, rect, rot)
            return self.ui.document:drawPagePart(pn, rect, rot)
        end or nil,
        current          = start_idx,
        rtl              = self.rtl,
        prefetched_bb    = initial_prefetch_bb,
        prefetched_index = initial_prefetch_index,
        on_next_page     = function() self:goNextPage() end,
        on_prev_page     = function() self:goPrevPage() end,
        on_exit          = function()
            -- page_bb ya es propiedad del widget y se libera en onCloseWidget.
            -- Aquí solo navegamos de vuelta a la página correcta.
            self.ui:handleEvent(Event:new("GotoPage", self.current_pageno))
        end,
    }

    self.active_widget = widget
    if self._detecting_msg then
        UIManager:close(self._detecting_msg)
        self._detecting_msg = nil
    end
    UIManager:show(widget)
    collectgarbage("collect")
end

function ReaderMangaPanel:goNextPage()
    local doc = self.ui.document
    local ok_total, total = pcall(function() return doc:getPageCount() end)
    if ok_total and self.current_pageno >= total then
        if self.active_widget then UIManager:close(self.active_widget) end
        self.ui:handleEvent(Event:new("GotoPage", self.current_pageno))
        return
    end

    local msg = InfoMessage:new{ text = _("Detectando paneles...") }
    self._detecting_msg = msg
    UIManager:show(msg)

    self.ui:handleEvent(Event:new("GotoViewRel", 1))
    UIManager:scheduleIn(0.2, function() self:_doStartPanelMode(false) end)
end

function ReaderMangaPanel:goPrevPage()
    if self.current_pageno <= 1 then
        if self.active_widget then UIManager:close(self.active_widget) end
        self.ui:handleEvent(Event:new("GotoPage", self.current_pageno))
        return
    end

    local msg = InfoMessage:new{ text = _("Detectando paneles...") }
    self._detecting_msg = msg
    UIManager:show(msg)

    self.ui:handleEvent(Event:new("GotoViewRel", -1))
    UIManager:scheduleIn(0.2, function() self:_doStartPanelMode(true) end)
end

function ReaderMangaPanel:onCloseDocument()
    if self.active_widget then
        UIManager:close(self.active_widget)
        self.active_widget = nil
    end
    -- El plugin ya no tiene page_bb (es propiedad del widget).
    -- Solo limpiamos el caché de páginas prefetcheadas.
    if self.panel_cache then
        for _, entry in pairs(self.panel_cache) do
            if entry.page_bb then entry.page_bb:free() end
        end
        self.panel_cache = nil
    end
end

return ReaderMangaPanel