-- Cat Q10 控制台：cricli / atcli 命令封装与 modem 输出解析
local util = require "catq10.util"

local M = {}

M.CRICLI = "/usr/bin/cricli"
M.ATCLI = "/usr/bin/atcli"

function M.cricli(cmd)
	return util.sh(M.CRICLI .. " " .. cmd)
end

function M.atcli(arg)
	return util.sh(M.ATCLI .. " " .. arg)
end

local function kv_fields(line, sep)
	local f, i = {}, 1
	for part in (line .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do
		f[i] = part
		i = i + 1
	end
	return f
end

function M.parse_ecell(raw)
	raw = raw or M.atcli("'AT+ECELL'")
	local line = raw:match("%+ECELL:%s*([^\r\n]+)")
	if not line then return nil end

	local f = kv_fields(line, ",")

	local n = tonumber(f[1]) or 0
	local rsrp_raw = tonumber(f[8])
	local sinr_raw = tonumber(f[13])
	local rsrp, sinr

	if rsrp_raw and rsrp_raw ~= 255 then rsrp = rsrp_raw - 156 end
	if sinr_raw and sinr_raw ~= 255 then
		sinr = math.floor((sinr_raw * 0.5 - 23) * 10 + 0.5) / 10
	end

	local list = {}
	for i = 0, n do
		local base = 7 + i * 15
		local p = tonumber(f[base])
		if p then
			local rr = tonumber(f[base + 1])
			local ss = tonumber(f[base + 6])
			list[#list + 1] = {
				pci = p,
				arfcn = tonumber(f[base + 9]),
				rsrp = (rr and rr ~= 255) and (rr - 156) or nil,
				sinr = (ss and ss ~= 255)
					and (math.floor((ss * 0.5 - 23) * 10 + 0.5) / 10) or nil,
				serving = (i == 0)
			}
		end
	end

	return {
		neighbors = n,
		list = list,
		tac_hex = f[4],
		pci = tonumber(f[7]),
		arfcn = tonumber(f[16]),
		rsrp = rsrp,
		sinr = sinr
	}
end

-- 解析 cricli get_ca_meas 的 NR 载波测量表（PCC + SCC1..SCCn 的 RSRP/rank）
function M.parse_ca_meas(raw)
	raw = raw or M.cricli("get_ca_meas")
	local list = {}
	for role, pl, rank, brsrp in raw:gmatch(
		"([%a]+%d*)%s*%-%s*path_loss:%s*(%-?%d+)%s*dbm%s*,%s*(%d+)%s*rank%s*,%s*brsrp:%s*(%-?%d+)%s*%a*%s*,") do
		local low = role:lower()
		list[#list + 1] = {
			role = (low == "pcc") and "PCELL" or role:upper(),
			rsrp = tonumber(brsrp),
			rank = tonumber(rank),
			path_loss = tonumber(pl)
		}
	end
	return list
end

-- 解析 cricli get_cell_info 的主/辅载波频段、PCI、ARFCN、带宽码
function M.parse_cell_info(raw)
	raw = raw or M.cricli("get_cell_info")
	local info = { pcc = {}, sccs = {} }
	info.pcc.band = util.tonum(raw:match("pcc_band:%s*(%d+)"))
	info.pcc.pci = util.tonum(raw:match("pcc_pci:%s*(%d+)"))
	info.pcc.arfcn = util.tonum(raw:match("pcc_arfcn:%s*(%d+)"))
	info.pcc.bw_code = util.tonum(raw:match("pcc_dl_bandwidth:%s*(%d+)"))
	local cur
	for line in raw:gmatch("[^\r\n]+") do
		if line:find("scc_type:", 1, true) then
			cur = { role = "SCC" .. (#info.sccs + 1) }
			info.sccs[#info.sccs + 1] = cur
		end
		if cur then
			local v = util.tonum(line:match("scc_band:%s*(%d+)"))
			if v then cur.band = v end
			v = util.tonum(line:match("scc_pci:%s*(%d+)"))
			if v then cur.pci = v end
			v = util.tonum(line:match("scc_arfcn:%s*(%d+)"))
			if v then cur.arfcn = v end
			v = util.tonum(line:match("scc_dl_bandwidth:%s*(%d+)"))
			if v then cur.bw_code = v end
			v = util.tonum(line:match("scc_state:%s*(%d+)"))
			if v then cur.state = v end
		end
	end
	return info
end

-- 解析 AT+C5GQOSRDP 的签约速率：
-- +C5GQOSRDP: <cid>,<5QI>,<DL_GBR>,<UL_GBR>,<DL_MBR>,<UL_MBR>,<DL_AMBR>,<UL_AMBR>（kbps）
function M.parse_qos(raw)
	local qline = (raw or ""):match("%+C5GQOSRDP:([^\r\n]*)")
	if not qline then return nil end
	local qf = kv_fields(qline, ",")
	return {
		cid = util.tonum(qf[1]),
		qi = util.tonum(qf[2]),
		dl_kbps = util.tonum(qf[7]),
		ul_kbps = util.tonum(qf[8])
	}
end

return M
