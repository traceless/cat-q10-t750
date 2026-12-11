-- Cat Q10 控制台：CGI 输出与请求读取
local jsonc = require "luci.jsonc"
local util = require "catq10.util"

local M = {}

local REASON = {
	[200] = "OK", [400] = "Bad Request", [401] = "Unauthorized",
	[403] = "Forbidden", [404] = "Not Found", [405] = "Method Not Allowed",
	[409] = "Conflict", [500] = "Internal Server Error"
}

function M.raw(s)
	io.write("Content-Type: application/json; charset=utf-8\r\n")
	io.write("Cache-Control: no-store\r\n")
	io.write("X-Content-Type-Options: nosniff\r\n")
	io.write("X-Frame-Options: SAMEORIGIN\r\n")
	io.write("\r\n")
	io.write(s)
end

function M.out(tbl, code)
	if code then
		io.write(string.format("Status: %d %s\r\n", code, REASON[code] or "Error"))
	end
	M.raw(jsonc.stringify(tbl))
end

function M.fail(msg, code)
	M.out({ ok = false, error = msg }, code or 400)
end

-- uhttpd 不向 CGI 透传自定义请求头，因此 POST 体统一只读一次，CSRF 走 body 字段
function M.read_body()
	local len = tonumber(util.env("CONTENT_LENGTH"))
	if not len or len <= 0 then return {} end
	local raw = io.stdin:read(len)
	if not raw or raw == "" then return {} end
	local ok, data = pcall(jsonc.parse, raw)
	if ok and type(data) == "table" then return data end
	return {}
end

function M.is_method(m)
	return util.env("REQUEST_METHOD"):upper() == m
end

function M.send_csv(filename, rows)
	io.write("Content-Type: text/csv; charset=utf-8\r\n")
	io.write('Content-Disposition: attachment; filename="' .. filename .. '"\r\n')
	io.write("Cache-Control: no-store\r\n\r\n")
	io.write(table.concat(rows, "\n") .. "\n")
end

return M
