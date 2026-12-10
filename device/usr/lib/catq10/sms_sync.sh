#!/bin/sh
# Cat Q10: 定期把 SIM 中的新短信同步到厂商 smsDB.db
while true; do
	if mkdir /tmp/cq10_sms_sync.lock 2>/dev/null; then
		/sbin/sms_handler >/dev/null 2>&1
		rmdir /tmp/cq10_sms_sync.lock 2>/dev/null
	fi
	sleep 20
done
