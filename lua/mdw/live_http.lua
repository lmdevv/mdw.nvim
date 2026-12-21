local M = {}

local MAX_REQUEST_BYTES = 1024 * 1024

local MIME_TYPES = {
  png = "image/png",
  jpg = "image/jpeg",
  jpeg = "image/jpeg",
  gif = "image/gif",
  webp = "image/webp",
  svg = "image/svg+xml",
  avif = "image/avif",
  ico = "image/x-icon",
  pdf = "application/pdf",
  css = "text/css; charset=utf-8",
  js = "application/javascript; charset=utf-8",
  html = "text/html; charset=utf-8",
  json = "application/json; charset=utf-8",
  txt = "text/plain; charset=utf-8",
}

function M.parse_request(raw)
  if type(raw) ~= "string" then
    return { status = "error", code = 400, reason = "Bad Request" }
  end

  local header_end = raw:find("\r\n\r\n", 1, true)
  if not header_end then
    if #raw > MAX_REQUEST_BYTES then
      return { status = "error", code = 413, reason = "Payload Too Large" }
    end
    return { status = "incomplete" }
  end

  if header_end + 3 > MAX_REQUEST_BYTES then
    return { status = "error", code = 413, reason = "Payload Too Large" }
  end

  local header_block = raw:sub(1, header_end - 1)
  local first_sep = header_block:find("\r\n", 1, true)
  local req_line = first_sep and header_block:sub(1, first_sep - 1) or header_block

  local method, target, version = req_line:match("^([A-Z]+)%s+(%S+)%s+(HTTP/%d+%.%d+)$")
  if not method or not target or not version then
    return { status = "error", code = 400, reason = "Bad Request" }
  end

  local headers = {}
  if first_sep then
    local pos = first_sep + 2
    while pos <= #header_block do
      local next_sep = header_block:find("\r\n", pos, true)
      local line = next_sep and header_block:sub(pos, next_sep - 1) or header_block:sub(pos)
      local key, value = line:match("^([^:%s]+)%s*:%s*(.-)%s*$")
      if not key then
        return { status = "error", code = 400, reason = "Bad Request" }
      end
      local lower_key = key:lower()
      if lower_key == "content-length" and headers[lower_key] ~= nil and headers[lower_key] ~= value then
        return { status = "error", code = 400, reason = "Bad Request" }
      end
      headers[lower_key] = value
      if not next_sep then
        break
      end
      pos = next_sep + 2
    end
  end

  if headers["transfer-encoding"] ~= nil then
    return { status = "error", code = 501, reason = "Not Implemented" }
  end

  local content_length = 0
  if headers["content-length"] ~= nil then
    if not headers["content-length"]:match("^%d+$") then
      return { status = "error", code = 400, reason = "Bad Request" }
    end
    content_length = tonumber(headers["content-length"])
    if not content_length or content_length < 0 then
      return { status = "error", code = 400, reason = "Bad Request" }
    end
  end

  local body_start = header_end + 4
  local total = (body_start - 1) + content_length
  if total > MAX_REQUEST_BYTES then
    return { status = "error", code = 413, reason = "Payload Too Large" }
  end

  if #raw < total then
    return { status = "incomplete" }
  end

  local body = content_length > 0 and raw:sub(body_start, total) or ""
  local path, query = target:match("^([^?]*)%??(.*)$")

  return {
    status = "ok",
    method = method,
    target = target,
    path = path or target,
    query = query or "",
    headers = headers,
    body = body,
    consumed = total,
  }
end

function M.format_response(code, reason, headers, body)
  body = body or ""
  local out_headers = {}
  local has_length = false
  local has_connection = false
  local keys = {}

  for k, v in pairs(headers or {}) do
    local lower = k:lower()
    if lower == "content-length" then
      has_length = true
    elseif lower == "connection" then
      has_connection = true
    end
    keys[#keys + 1] = k
    out_headers[k] = tostring(v)
  end

  if not has_length then
    keys[#keys + 1] = "Content-Length"
    out_headers["Content-Length"] = tostring(#body)
  end
  if not has_connection then
    keys[#keys + 1] = "Connection"
    out_headers["Connection"] = "close"
  end

  table.sort(keys)
  local parts = {
    string.format("HTTP/1.1 %d %s", code, reason),
  }
  for _, k in ipairs(keys) do
    parts[#parts + 1] = k .. ": " .. out_headers[k]
  end
  return table.concat(parts, "\r\n") .. "\r\n\r\n" .. body
end

function M.format_sse_headers()
  return table.concat({
    "HTTP/1.1 200 OK",
    "Content-Type: text/event-stream; charset=utf-8",
    "Cache-Control: no-cache",
    "Connection: keep-alive",
    "X-Accel-Buffering: no",
  }, "\r\n") .. "\r\n\r\n"
end

function M.format_sse(event, data_str)
  local parts = {}
  if type(event) == "string" and event ~= "" then
    parts[#parts + 1] = "event: " .. event:gsub("[\r\n]", "")
  end
  local text = tostring(data_str or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if nl then
      parts[#parts + 1] = "data: " .. text:sub(pos, nl - 1)
      pos = nl + 1
    else
      parts[#parts + 1] = "data: " .. text:sub(pos)
      break
    end
  end
  return table.concat(parts, "\n") .. "\n\n"
end

function M.url_decode(str)
  if type(str) ~= "string" then
    return ""
  end
  return (str:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

function M.url_encode_path(path)
  if type(path) ~= "string" then
    return ""
  end
  return (path:gsub("([^A-Za-z0-9%._~/%-])", function(ch)
    return string.format("%%%02X", ch:byte(1))
  end))
end

function M.mime_type(path)
  if type(path) ~= "string" then
    return "application/octet-stream"
  end
  local ext = path:match("%.([^./\\]+)$")
  if not ext then
    return "application/octet-stream"
  end
  return MIME_TYPES[ext:lower()] or "application/octet-stream"
end

return M
