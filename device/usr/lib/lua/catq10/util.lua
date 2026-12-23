-- Cat Q10 控制台：通用工具（环境变量、shell、文件、缓存）
local M = {}

function M.env(k)
	return os.getenv(k) or ""
end

function M.sh(cmd, secs)
	local full = cmd .. " 2>/dev/null"
	if secs then
		-- 后台看门狗：命令超过 secs 秒未结束则强杀，避免 modem 无响应拖死 CGI
		full = "( " .. cmd .. " ) 2>/dev/null & P=$!; " ..
			"( sleep " .. secs .. "; kill -9 $P 2>/dev/null ) >/dev/null 2>&1 & W=$!; " ..
			"wait $P; kill $W 2>/dev/null"
	end
	local f = io.popen(full)
	if not f then return "" end
	local out = f:read("*a") or ""
	f:close()
	return out
end

function M.rf(path)
	local f = io.open(path, "r")
	if not f then return "" end
	local s = f:read("*a") or ""
	f:close()
	return (s:gsub("%s+$", ""))
end

-- 简单的 /tmp 文件缓存（CGI 每次请求都是新进程）
function M.cache_read(key)
	local f = io.open("/tmp/cq10_cache_" .. key, "r")
	if not f then return nil, nil end
	local s = f:read("*a") or ""
	f:close()
	local ts, body = s:match("^(%d+)\n(.*)$")
	if not ts then return nil, nil end
	return tonumber(ts), body
end

function M.cache_write(key, body)
	local f = io.open("/tmp/cq10_cache_" .. key, "w")
	if not f then return end
	f:write(tostring(os.time()), "\n", body)
	f:close()
end

-- 写操作后主动失效缓存，避免前端读到变更前的旧数据
function M.cache_del(key)
	os.remove("/tmp/cq10_cache_" .. key)
end

function M.tonum(v)
	return tonumber(v)
end

function M.trim(s)
	return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

function M.getcookie(name)
	local c = M.env("HTTP_COOKIE")
	for k, v in c:gmatch("([^;=]+)=([^;]*)") do
		if M.trim(k) == name then return v end
	end
	return nil
end

function M.shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

function M.run_ok(cmd)
	local rc = os.execute(cmd)
	return rc == 0 or rc == true
end

-- 目录锁：WebUI 手动重拨与后台守护共用，避免并发 ifup 产生多个拨号实例
function M.lock_dir(path, stale)
	local now = os.time()
	for _ = 1, 2 do
		if M.run_ok("mkdir " .. path .. " 2>/dev/null") then
			local f = io.open(path .. "/ts", "w")
			if f then f:write(now) f:close() end
			return true
		end
		local f = io.open(path .. "/ts", "r")
		local t = f and tonumber(f:read("*l") or "") or nil
		if f then f:close() end
		if t and now - t <= (stale or 180) then return false end
		os.execute("rm -rf " .. path .. " 2>/dev/null")
	end
	return false
end

function M.unlock_dir(path)
	os.execute("rm -rf " .. path .. " 2>/dev/null")
end

return M
