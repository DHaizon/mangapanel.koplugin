--[[
    PanelDetector: Detección de paneles mediante proyección de brillo.

    Algoritmo:
    1. Construir perfil horizontal (brillo promedio por fila)
    2. Construir perfil vertical (brillo promedio por columna)
    3. Encontrar "canaletas" = regiones contiguas de píxeles claros
    4. Las bandas entre canaletas definen filas y columnas de paneles
    5. Ordenar según dirección de lectura (RTL/LTR)
--]]

local PanelDetector = {}
PanelDetector.__index = PanelDetector

-- Umbral de brillo para considerar un píxel como "blanco/canaleta" (0–255)
local LIGHT_THRESHOLD = 215
-- Mínimo de píxeles para que un panel sea válido
local MIN_PANEL_PX    = 60
-- Muestreo (cada N píxeles) para rendimiento en pantallas e-ink lentas
local SAMPLE_STEP     = 6

-- ── Helpers ──────────────────────────────────────────────────────────────────

local function brightness(color)
    return math.floor((color:getR() + color:getG() + color:getB()) / 3)
end

local function buildRowProfile(bb, w, h)
    local profile = {}
    local idx = 0
    for y = 0, h - 1, SAMPLE_STEP do
        idx = idx + 1
        local total, n = 0, 0
        for x = 0, w - 1, SAMPLE_STEP do
            total = total + brightness(bb:getPixel(x, y))
            n = n + 1
        end
        profile[idx] = n > 0 and (total / n) or 0
    end
    return profile
end

local function buildColProfile(bb, w, h)
    local profile = {}
    local idx = 0
    for x = 0, w - 1, SAMPLE_STEP do
        idx = idx + 1
        local total, n = 0, 0
        for y = 0, h - 1, SAMPLE_STEP do
            total = total + brightness(bb:getPixel(x, y))
            n = n + 1
        end
        profile[idx] = n > 0 and (total / n) or 0
    end
    return profile
end

-- Devuelve lista de {s, e} (índices 1-based, inclusivos) con regiones claras
local function findGutters(profile)
    local gutters, in_g, gs = {}, false, nil
    for i, v in ipairs(profile) do
        if v >= LIGHT_THRESHOLD then
            if not in_g then in_g, gs = true, i end
        else
            if in_g then
                table.insert(gutters, {gs, i - 1})
                in_g = false
            end
        end
    end
    if in_g then table.insert(gutters, {gs, #profile}) end
    return gutters
end

-- Convierte canaletas en bandas de contenido.
-- profile_len: número de entradas en el perfil (puede ser < total por muestreo)
-- px_total:    dimensión real en píxeles (para calcular la última banda)
-- step:        SAMPLE_STEP usado al construir el perfil
local function guttersToBands(gutters, profile_len, px_total, step)
    local bands, prev_px = {}, 0
    for _, g in ipairs(gutters) do
        local s_px = prev_px
        local e_px = (g[1] - 1) * step - 1   -- píxel justo antes de la canaleta
        if e_px >= s_px and (e_px - s_px + 1) >= MIN_PANEL_PX then
            table.insert(bands, {s_px, e_px})
        end
        prev_px = g[2] * step                 -- primer píxel después de la canaleta
    end
    if (px_total - prev_px) >= MIN_PANEL_PX then
        table.insert(bands, {prev_px, px_total - 1})
    end
    return bands
end

-- ── API pública ───────────────────────────────────────────────────────────────

--- Detecta paneles en un BlitBuffer.
--- @param bb        BlitBuffer  Imagen de la página completa
--- @param rtl       boolean     true = manga (der→izq), false = manhwa (izq→der)
--- @return          table       Lista de {x, y, w, h} en coords de píxel (0-based)
function PanelDetector:detect(bb, rtl)
    local w = bb:getWidth()
    local h = bb:getHeight()

    local row_profile = buildRowProfile(bb, w, h)
    local col_profile = buildColProfile(bb, w, h)

    local h_gutters = findGutters(row_profile)
    local v_gutters = findGutters(col_profile)

    local row_bands = guttersToBands(h_gutters, #row_profile, h, SAMPLE_STEP)
    local col_bands = guttersToBands(v_gutters, #col_profile, w, SAMPLE_STEP)

    -- Si no se detectaron divisiones → página entera como un solo panel
    if #row_bands == 0 then row_bands = {{0, h - 1}} end
    if #col_bands == 0 then col_bands = {{0, w - 1}} end

    local panels = {}
    for _, rb in ipairs(row_bands) do
        local row = {}
        for _, cb in ipairs(col_bands) do
            table.insert(row, {
                x = cb[1],
                y = rb[1],
                w = cb[2] - cb[1] + 1,
                h = rb[2] - rb[1] + 1,
            })
        end
        -- Orden dentro de cada fila
        table.sort(row, function(a, b)
            if rtl then return a.x > b.x else return a.x < b.x end
        end)
        for _, p in ipairs(row) do
            table.insert(panels, p)
        end
    end

    return panels
end

return PanelDetector