data=/var/lib/grafana
marker=$data/.recipients-unlocked
[ ! -e "$marker" ] || exit 0
if [ ! -e "$data/grafana.db" ]; then
  touch "$marker"
  exit 0
fi
dir=/tmp/unlock
mkdir -p "$dir/alerting"
ln -sfn /etc/grafana/provisioning/datasources "$dir/datasources"
ln -sfn /etc/grafana/provisioning/dashboards "$dir/dashboards"
printf '%s\n' 'apiVersion: 1' 'resetPolicies: [1]' 'deleteContactPoints:' \
  '  - orgId: 1' '    uid: email-default' > "$dir/alerting/unlock.yml"
GF_PATHS_PROVISIONING=$dir /run.sh > "$dir/log" 2>&1 &
pid=$!
done=false
i=0
while [ "$i" -lt 120 ] && kill -0 "$pid" 2> /dev/null; do
  if grep -q 'finished to provision alerting' "$dir/log"; then
    done=true
    break
  fi
  i=$((i + 1))
  sleep 1
done
kill "$pid" 2> /dev/null
wait "$pid"
if [ "$done" = true ]; then
  touch "$marker"
  echo 'The recipient and the notification policy of the earlier chart are removed. Set the recipients in Grafana.'
else
  # Grafana still starts. The next start tries again.
  echo 'The recipient of the earlier chart is not removed yet:'
  tail -n 20 "$dir/log"
fi
rm -rf "$dir"
exit 0
