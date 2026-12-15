-- Cat Q10 控制台：IPv6 公网访问开关（只放开 wan -> lan 转发）
local util = require "catq10.util"
local http = require "catq10.http"
local session = require "catq10.session"

local M = {}

-- 本模块管理的防火墙规则名，便于幂等增删与人工识别
local RULE_NAME = "Allow-IPv6-Forward"

local function uci_get(path)
	return util.trim(util.sh("uci -q get " .. path))
end

-- 按 name 选项查找本模块管理的规则；兼容具名 section（cfgXXXX）与匿名（@rule[N]）
local function rule_section()
	for line in util.sh("uci -q show firewall"):gmatch("[^\r\n]+") do
		local sec, typ = line:match("^firewall%.([%w_@%[%]]+)=(%w+)$")
		if sec and typ == "rule" and uci_get("firewall." .. sec .. ".name") == RULE_NAME then
			return sec
		end
	end
	return nil
end

-- 当前 WAN 侧的全球 IPv6 地址（取默认路由所在接口）
local function wan_ipv6()
	local dev = util.sh("ip -6 route show default"):match("dev%s+(%S+)")
	if not dev then return "" end
	local addr = util.sh("ip -6 addr show dev " .. util.shq(dev) .. " scope global")
		:match("inet6%s+([%x:]+)/")
	return addr or ""
end

function M.ipv6fw()
	local sec = rule_section()
	http.out({
		ok = true,
		forward = (sec ~= nil) and (uci_get("firewall." .. sec .. ".enabled") ~= "0"),
		wan_ipv6 = wan_ipv6()
	})
end

function M.ipv6fw_set(a)
	local body = a.body or {}
	local want = body.forward and true or false
	local sec = rule_section()

	if want then
		if not sec then
			sec = util.trim(util.sh("uci add firewall rule"))
			if sec == "" then
				http.fail("创建防火墙规则失败", 500)
				return
			end
		end
		local cmds = {
			"uci set firewall." .. sec .. ".name=" .. util.shq(RULE_NAME),
			"uci set firewall." .. sec .. ".src=" .. util.shq("wan"),
			"uci set firewall." .. sec .. ".dest=" .. util.shq("lan"),
			"uci set firewall." .. sec .. ".family=" .. util.shq("ipv6"),
			"uci set firewall." .. sec .. ".proto=" .. util.shq("all"),
			"uci set firewall." .. sec .. ".target=" .. util.shq("ACCEPT"),
			"uci set firewall." .. sec .. ".enabled=" .. util.shq("1"),
			"uci commit firewall"
		}
		if not util.run_ok(table.concat(cmds, " && ")) then
			http.fail("写入防火墙规则失败", 500)
			return
		end
	elseif sec then
		if not util.run_ok("uci delete firewall." .. sec .. " && uci commit firewall") then
			http.fail("删除防火墙规则失败", 500)
			return
		end
	end

	util.run_ok("/etc/init.d/firewall reload >/dev/null 2>&1")
	session.audit("ipv6fw.set", "forward=" .. (want and "1" or "0"))

	http.out({
		ok = true,
		forward = want,
		wan_ipv6 = wan_ipv6()
	})
end

return M
