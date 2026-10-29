-- Converte o Scrapbook do jogo (screens/redux/scrapbookdata.lua) em JSON.
--
-- O arquivo e um literal de tabela Lua gerado pelo proprio jogo
-- (d_createscrapbookdata em debugcommands.lua). Rodar ele no lua de verdade e
-- mais seguro que tentar entender a sintaxe com regex.
--
-- uso: lua scrapbook2json.lua <scrapbookdata.lua> > saida.json

local caminho = arg[1]
local dados = dofile(caminho)

local function esc(s)
    return (s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' end
        if c == "\\" then return "\\\\" end
        if c == "\n" then return "\\n" end
        return string.format("\\u%04x", c:byte())
    end))
end

local function eh_lista(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    for i = 1, n do if t[i] == nil then return false end end
    return true
end

local function enc(v)
    local tv = type(v)
    if tv == "string" then return '"' .. esc(v) .. '"' end
    if tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        return string.format("%.10g", v)
    end
    if tv == "boolean" then return tostring(v) end
    if tv == "table" then
        local partes = {}
        if eh_lista(v) then
            for _, x in ipairs(v) do partes[#partes + 1] = enc(x) end
            return "[" .. table.concat(partes, ",") .. "]"
        end
        local chaves = {}
        for k in pairs(v) do chaves[#chaves + 1] = tostring(k) end
        table.sort(chaves)
        for _, k in ipairs(chaves) do
            local x = v[k]
            if x == nil then x = v[tonumber(k)] end
            partes[#partes + 1] = '"' .. esc(k) .. '":' .. enc(x)
        end
        return "{" .. table.concat(partes, ",") .. "}"
    end
    return "null"
end

io.write(enc(dados))
