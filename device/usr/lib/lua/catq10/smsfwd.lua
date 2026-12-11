-- Cat Q10 控制台：短信转发配置
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"
local jsonc = require "luci.jsonc"

local M = {}

local FWD_CFG = "/data/catq10/forward.json"
local FWD_STATE = "/data/catq10/forward_state.json"
local FWD_LOG = "/data/catq10/forward.log"

local FWD_TYPE_NAME = { dingtalk = "钉钉", feishu = "飞书", email = "邮件" }

-- 兼容旧版固定三渠道配置，统一转成 channels 列表
local function fwd_norm(cfg)
	if type(cfg) ~= "table" then return { enabled = false, channels = {} } end
	if type(cfg.channels) == "table" then return cfg end
	local list = {}
	for _, name in ipairs({ "dingtalk", "feishu", "email" }) do
		local ch = cfg[name]
		if type(ch) == "table" then
			ch.id = ch.id or ("legacy-" .. name)
			ch.type = name
			ch.name = ch.name or FWD_TYPE_NAME[name]
			list[#list + 1] = ch
		end
	end
	return { enabled = cfg.enabled and true or false, channels = list }
end

function M.forward()
	local cfg = fwd_norm(jsonc.parse(util.rf(FWD_CFG)))
	local st = jsonc.parse(util.rf(FWD_STATE))
	if type(st) ~= "table" then st = {} end
	local lines = {}
	for line in util.sh("tail -n 10 " .. FWD_LOG .. " 2>/dev/null"):gmatch("[^\r\n]+") do
		lines[#lines + 1] = line
	end
	http.out({ ok = true, config = cfg, state = st, log = lines })
end

function M.forward_set(a)
	local cfg = a.body.config
	if type(cfg) ~= "table" or type(cfg.channels) ~= "table" then
		http.fail("配置格式错误", 400) return
	end
	if #cfg.channels > 20 then http.fail("最多支持 20 个转发渠道", 400) return end

	local function str(v, max)
		if type(v) ~= "string" then return "" end
		v = util.trim(v)
		if #v > (max or 500) then return nil end
		return v
	end
	local function is_url(v)
		return v ~= nil and v:match("^https?://%S+$") ~= nil
	end

	local clean = { enabled = cfg.enabled and true or false, channels = {} }
	for i, ch in ipairs(cfg.channels) do
		if type(ch) ~= "table" then http.fail("渠道格式错误", 400) return end
		local ctype = ch.type
		if ctype ~= "dingtalk" and ctype ~= "feishu" and ctype ~= "email" then
			http.fail("不支持的渠道类型", 400) return
		end
		local id = str(ch.id, 40) or ""
		if id == "" or not id:match("^[%w_%-]+$") then id = "ch" .. i end
		local name = str(ch.name, 60) or ""
		if name == "" then name = FWD_TYPE_NAME[ctype] .. " " .. i end
		local item = { id = id, type = ctype, name = name, enabled = ch.enabled and true or false }

		if ctype == "email" then
			local host = str(ch.host, 200)
			local from = str(ch.from, 200)
			local to = str(ch.to, 500)
			local user = str(ch.user, 200)
			local pass = str(ch.pass, 200)
			if not host or not from or not to or not user or not pass then
				http.fail("邮件配置过长", 400) return
			end
			local port = tonumber(ch.port) or 465
			if port < 1 or port > 65535 then http.fail("SMTP 端口无效", 400) return end
			local tls = ch.tls
			if tls ~= "ssl" and tls ~= "starttls" and tls ~= "none" then tls = "ssl" end
			item.host, item.port, item.tls = host, port, tls
			item.user, item.pass, item.from, item.to = user, pass, from, to
			if item.enabled and (host == "" or from == "" or to == "") then
				http.fail("「" .. name .. "」需要填写 SMTP 主机、发件人和收件人", 400) return
			end
		else
			local url = str(ch.url, 500)
			local secret = str(ch.secret, 200)
			if not url or not secret then http.fail("Webhook 或密钥过长", 400) return end
			item.url, item.secret = url, secret
			if item.enabled and not is_url(url) then
				http.fail("「" .. name .. "」需要填写 http(s) Webhook 地址", 400) return
			end
		end
		clean.channels[#clean.channels + 1] = item
	end

	local f = io.open(FWD_CFG, "w")
	if not f then http.fail("保存转发配置失败", 500) return end
	f:write(jsonc.stringify(clean))
	f:close()
	os.execute("chmod 600 " .. FWD_CFG)

	local names = {}
	for _, ch in ipairs(clean.channels) do
		if ch.enabled then names[#names + 1] = ch.name end
	end
	session.audit("forward.set", (clean.enabled and "on" or "off") ..
		" channels=" .. table.concat(names, ","))
	http.out({ ok = true, message = "转发配置已保存" })
end

function M.forward_test()
	local raw = util.sh("lua /usr/lib/catq10/forward.lua --test")
	local res = jsonc.parse(raw)
	if type(res) ~= "table" then
		http.fail("测试失败：" .. raw:sub(1, 200), 500)
		return
	end
	session.audit("forward.test", res.ok and "ok" or (res.error or "failed"))
	http.out(res)
end

return M
