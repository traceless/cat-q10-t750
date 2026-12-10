#!/bin/sh
# Cat Q10: 定期把 SIM 中的新短信同步到 smsDB.db
# 说明：不再调用 /sbin/sms_handler，其 cricli light_msg_list 会让 modem WMS 失效
while true; do
	if mkdir /tmp/cq10_sms_sync.lock 2>/dev/null; then
		/usr/bin/lua /usr/lib/catq10/sms_sync.lua >/dev/null 2>&1
		rmdir /tmp/cq10_sms_sync.lock 2>/dev/null
	fi
	sleep 30
done
