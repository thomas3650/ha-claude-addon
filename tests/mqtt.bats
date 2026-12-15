load helpers

# Home Assistant sees the jobs through MQTT. The stand-ins: mosquitto_pub
# writes each message to a file of its own (its arguments, its standard
# input and the config folder it was given), and curl answers the
# Supervisor's broker question and keeps what it would send.
stub_mqtt() {
  export SUPERVISOR_TOKEN=tok-123
  export HC_LIMIT_BIN="$BATS_TEST_DIRNAME/../ha-claude/rootfs/usr/local/bin/ha-claude-limit"
  export HC_MQTT_DIR="$BATS_TEST_TMPDIR/mqtt-conf"
  PUB="$BATS_TEST_TMPDIR/pub"; mkdir -p "$PUB"; : > "$PUB/all"
  SENT="$BATS_TEST_TMPDIR/sent"; mkdir -p "$SENT"
  BROKER='{"result":"ok","data":{"host":"core-mosquitto","port":1883,"ssl":false,"username":"addons","password":"s3cret-pw","protocol":"3.1.1"}}'
  # A program, not a function: it runs under the time limit. It fails
  # while the file MQTT_DOWN exists, and takes MQTT_DELAY seconds.
  export PUB MQTT_DOWN="$BATS_TEST_TMPDIR/mqtt-down" MQTT_DELAY=0
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/mosquitto_pub" <<'EOT'
#!/usr/bin/env bash
topic="" prev=""
for a in "$@"; do [[ "$prev" == -t ]] && topic="$a"; prev="$a"; done
if [[ " $* " == *" -n "* ]]; then payload=""; else payload="$(cat)"; fi
sleep "${MQTT_DELAY:-0}"
[[ -e "$MQTT_DOWN" ]] && exit 5
printf '%s\t%s\t%s\t%s\n' "$*" "${XDG_CONFIG_HOME:-}" "${#payload}" "$topic" >> "$PUB/all"
printf '%s' "$payload" > "$PUB/$(tr '/' '_' <<<"$topic")"
EOT
  chmod +x "$BATS_TEST_TMPDIR/bin/mosquitto_pub"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  curl() {
    local a
    printf '%s\n' "$*" >> "$SENT/args"
    cat >> "$SENT/stdin"
    for a in "$@"; do [[ "$a" == @* ]] && cat "${a#@}" >> "$SENT/bodies"; done
    if [[ "$*" == *"/services/mqtt"* ]]; then
      [[ -n "$BROKER" ]] || return 22
      printf '%s' "$BROKER"
    fi
    return 0
  }
}

teardown() {
  declare -F mqtt_listen_stop >/dev/null && mqtt_listen_stop
  declare -F jobs_stop >/dev/null && jobs_stop
  return 0
}

load_mqtt() {
  load_lib options env layout morning result jobs fixed mqtt
  ensure_layout
  stub_mqtt
  TODAY="$(date +%F)"
}

days_after() {
  jq -rn --arg d "$1" --argjson n "$2" '$d | strptime("%Y-%m-%d") | mktime + $n * 86400 | strftime("%Y-%m-%d")'
}

job_file() {
  jq -n --arg today "$TODAY" --arg end "$(days_after "$TODAY" 14)" \
    '{agent: "job-web", task: "Find the lowest price of a kettle.", schedule: {every_hours: 4},
      end: $end, enabled: true, created: $today}' \
    | jq "${2:-.}" > "$HC_JOBS/$1.json"
}

# fixed_job <name> - a fixed job: the file in the working folder and the
# placed copy. The agent is made up.
fixed_job() {
  mkdir -p "$HC_WORKSPACE/jobs" "$HC_WORKSPACE/.claude/agents"
  jq -nc --arg n "$1" '{agent: $n, run_by: "automation", schedule: {time: "06:30"}, task: "Test.", enabled: true}' \
    > "$HC_WORKSPACE/jobs/$1.json"
  touch "$HC_WORKSPACE/.claude/agents/$1.md"
  cp "$HC_WORKSPACE/jobs/$1.json" "$HC_JOBS/$1.json"
}

# msg <topic> - the last message published on the topic.
msg() { cat "$PUB/$(tr '/' '_' <<<"$1")"; }

@test "the broker's login goes to the clients' own config files, for root only, and on no command line" {
  load_mqtt
  mqtt_config
  [ "$(stat -c %a "$HC_MQTT_DIR" 2>/dev/null || stat -f %Lp "$HC_MQTT_DIR")" = 700 ]
  for f in mosquitto_pub mosquitto_sub; do
    [ "$(stat -c %a "$HC_MQTT_DIR/$f" 2>/dev/null || stat -f %Lp "$HC_MQTT_DIR/$f")" = 600 ]
    [ "$(cat "$HC_MQTT_DIR/$f")" = $'-h core-mosquitto\n-p 1883\n-u addons\n-P s3cret-pw' ]
  done
  grep -q "/services/mqtt" "$SENT/args"
  run grep tok-123 "$SENT/args"
  [ "$status" -eq 1 ]
  grep -q "Bearer tok-123" "$SENT/stdin"
  job_file price
  mqtt_publish_job price
  run grep -e s3cret -e addons "$PUB/all"
  [ "$status" -eq 1 ]
  [ "$(cut -f 2 "$PUB/all" | sort -u)" = "$HC_MQTT_DIR" ]
}

@test "a broker answer with a line break or a missing field is refused, and nothing is written" {
  load_mqtt
  BROKER='{"result":"ok","data":{"host":"h\n-P x","port":1883,"username":"u","password":"p"}}'
  run mqtt_config
  [ "$status" -eq 1 ]
  [ ! -e "$HC_MQTT_DIR/mosquitto_pub" ]
  BROKER='{"result":"ok","data":{"host":"h","port":1883,"username":"u"}}'
  run mqtt_config
  [ "$status" -eq 1 ]
  [ ! -e "$HC_MQTT_DIR/mosquitto_pub" ]
}

@test "without a broker the tick checks the files, runs no job, publishes nothing and says so once" {
  load_mqtt
  BROKER=""
  mkdir -p "$HC_WORKSPACE/.claude/agents"; touch "$HC_WORKSPACE/.claude/agents/job-web.md"
  job_file price
  jobs_tick 2> "$BATS_TEST_TMPDIR/first"
  grep -q "no MQTT broker" "$BATS_TEST_TMPDIR/first"
  jobs_tick 2> "$BATS_TEST_TMPDIR/second"
  run grep "no MQTT broker" "$BATS_TEST_TMPDIR/second"
  [ "$status" -eq 1 ]
  [ "$(jq -r .status "$HC_JOB_STATE/price.json")" = idle ]
  [ ! -e "$HC_JOB_STATE/price.pid" ]
  [ ! -s "$PUB/all" ]
}

@test "a job is published as six retained entities of one device, and a retained state" {
  load_mqtt
  mqtt_config
  job_file price
  mqtt_publish_job price
  for e in sensor/ha_claude_job_price_status sensor/ha_claude_job_price_next_run \
           sensor/ha_claude_job_price_last_run sensor/ha_claude_job_price_finding \
           binary_sensor/ha_claude_job_price_notify switch/ha_claude_job_price_enabled; do
    topic="homeassistant/$e/config"
    grep -q $'\t'"$topic"'$' "$PUB/all"
    [[ "$(grep $'\t'"$topic"'$' "$PUB/all" | cut -f 1)" == *"-r"* ]]
    [ "$(msg "$topic" | jq -r '.unique_id')" = "${e#*/}" ]
    [ "$(msg "$topic" | jq -r '.default_entity_id')" = "${e%%/*}.${e#*/}" ]
    [ "$(msg "$topic" | jq -c '.device.identifiers')" = '["ha_claude_jobs"]' ]
    [ "$(msg "$topic" | jq -r '.device.name')" = "HA Claude jobs" ]
    [ "$(msg "$topic" | jq -r '.state_topic')" = "ha_claude/jobs/price/state" ]
  done
  [ "$(msg homeassistant/sensor/ha_claude_job_price_next_run/config | jq -r .device_class)" = timestamp ]
  [ "$(msg homeassistant/sensor/ha_claude_job_price_last_run/config | jq -r .device_class)" = timestamp ]
  [ "$(msg homeassistant/switch/ha_claude_job_price_enabled/config | jq -r .command_topic)" = "ha_claude/jobs/price/enabled/set" ]
  [[ "$(grep $'\t'"ha_claude/jobs/price/state"'$' "$PUB/all" | cut -f 1)" == *"-r"* ]]
  state="$(msg ha_claude/jobs/price/state)"
  [ "$(jq -r .status <<<"$state")" = idle ]
  [ "$(jq -r .enabled <<<"$state")" = ON ]
  [ "$(jq -r .notify <<<"$state")" = OFF ]
  [ "$(jq -r .type <<<"$state")" = web ]
  [ "$(jq -r .task <<<"$state")" = "Find the lowest price of a kettle." ]
  [ "$(jq -c .schedule <<<"$state")" = '{"every_hours":4}' ]
  grep -qx price "$HC_JOB_STATE/published"
}

@test "the state carries the run's result, its times as timestamps, and the last 20 tool calls, short and plain" {
  load_mqtt
  mqtt_config
  job_file price
  jq -n '{first_seen: "2026-11-18", status: "ok", last_run: 1795000000, next_run: 1795014400,
          notify: true, finding: "Lowest\u0007 299 kr", text: "a\nb\u001bc"}' > "$HC_JOB_STATE/price.json"
  mkdir -p "$HC_JOB_RESULTS"
  for i in $(seq 1 25); do
    jq -cn --argjson i "$i" '{ts: "t", job: "price", type: "web", tool: "WebFetch", input: {url: ("http://x/" + ($i | tostring) + "/" + ("y" * 300))}}'
  done > "$HC_JOB_RESULTS/price.log.jsonl"
  echo 'not json' >> "$HC_JOB_RESULTS/price.log.jsonl"
  mqtt_publish_job price
  state="$(msg ha_claude/jobs/price/state)"
  [ "$(jq -r .finding <<<"$state")" = "Lowest 299 kr" ]
  [ "$(jq -r .text <<<"$state")" = $'a\nbc' ]
  [ "$(jq -r .notify <<<"$state")" = ON ]
  [ "$(jq -r .last_run <<<"$state")" = "$(jq -rn '1795000000 | todate')" ]
  [ "$(jq -r .next_run <<<"$state")" = "$(jq -rn '1795014400 | todate')" ]
  [ "$(jq '.calls | length' <<<"$state")" = 20 ]
  [ "$(jq -r '.calls[0].tool' <<<"$state")" = WebFetch ]
  [[ "$(jq -r '.calls[0].input' <<<"$state")" == *'http://x/6/'* ]]
  [ "$(jq '[.calls[].input | length] | max' <<<"$state")" -le 200 ]
}

@test "the run log is read through a copy the Claude user makes" {
  load_mqtt
  mqtt_config
  job_file price
  mkdir -p "$HC_JOB_RESULTS"
  printf '{"tool":"WebSearch","input":{"query":"q"}}\n' > "$HC_JOB_RESULTS/price.log.jsonl"
  as_claude() { echo "as_claude $*" >> "$BATS_TEST_TMPDIR/as"; "$@"; }
  mqtt_publish_job price
  grep -q "tail -c .* -- $HC_JOB_RESULTS/price.log.jsonl" "$BATS_TEST_TMPDIR/as"
  [ "$(msg ha_claude/jobs/price/state | jq -r '.calls[0].tool')" = WebSearch ]
}

@test "an invalid or unreadable job file is still shown, with its status" {
  load_mqtt
  mqtt_config
  printf 'not json' > "$HC_JOBS/price.json"
  jq -n '{first_seen: "2026-11-18", status: "invalid", error: "shape"}' > "$HC_JOB_STATE/price.json"
  mqtt_publish_job price
  [ "$(msg ha_claude/jobs/price/state | jq -r .status)" = invalid ]
  [ "$(msg ha_claude/jobs/price/state | jq -r .enabled)" = OFF ]
}

@test "a job that is gone is removed: an empty retained config for each entity, and an empty state" {
  load_mqtt
  mqtt_config
  job_file price
  mqtt_publish_job price
  : > "$PUB/all"
  rm "$HC_JOBS/price.json"
  jobs_on_change price
  [ "$(grep -c $'\t'homeassistant/ "$PUB/all")" -eq 6 ]
  grep -q $'\t'ha_claude/jobs/price/state'$' "$PUB/all"
  while IFS=$'\t' read -r args _ _ topic; do
    [[ " $args " == *" -r "* && " $args " == *" -n "* ]]
  done < "$PUB/all"
  run grep -x price "$HC_JOB_STATE/published"
  [ "$status" -eq 1 ]
}

@test "at start everything is published again, and what has no file is removed" {
  load_mqtt
  mqtt_config
  job_file price
  printf 'price\ngone\n' > "$HC_JOB_STATE/published"
  mqtt_republish_all
  [ "$(msg ha_claude/jobs/price/state | jq -r .status)" = idle ]
  grep -q $'\t'homeassistant/switch/ha_claude_job_gone_enabled/config'$' "$PUB/all"
  [ -z "$(msg homeassistant/switch/ha_claude_job_gone_enabled/config)" ]
  [ "$(cat "$HC_JOB_STATE/published")" = price ]
}

@test "a state change publishes the job" {
  load_mqtt
  mqtt_config
  job_file price
  jobs_tick
  [ "$(msg ha_claude/jobs/price/state | jq -r .status)" != "" ]
}

@test "the switch turns a job off by changing enabled only, as the Claude user" {
  load_mqtt
  mqtt_config
  job_file price '.notify = "below 300"'
  before="$(jq -S 'del(.enabled)' "$HC_JOBS/price.json")"
  as_claude() { echo "as_claude $*" >> "$BATS_TEST_TMPDIR/as"; "$@"; }
  mqtt_on_switch "ha_claude/jobs/price/enabled/set OFF"
  [ "$(jq -r .enabled "$HC_JOBS/price.json")" = false ]
  [ "$(jq -S 'del(.enabled)' "$HC_JOBS/price.json")" = "$before" ]
  grep -q "mv -f" "$BATS_TEST_TMPDIR/as"
  [ "$(msg ha_claude/jobs/price/state | jq -r .enabled)" = OFF ]
  mqtt_on_switch "ha_claude/jobs/price/enabled/set ON"
  [ "$(jq -r .enabled "$HC_JOBS/price.json")" = true ]
  [ "$(msg ha_claude/jobs/price/state | jq -r .enabled)" = ON ]
  ls -A "$HC_JOBS" > "$BATS_TEST_TMPDIR/left"
  [ "$(grep -v -x -e price.json -e ended -e .requests "$BATS_TEST_TMPDIR/left")" = "" ]
}

@test "the switch accepts only ON or OFF, for a job file that exists" {
  load_mqtt
  mqtt_config
  job_file price '.enabled = false'
  cp "$HC_JOBS/price.json" "$BATS_TEST_TMPDIR/before"
  for line in "ha_claude/jobs/price/enabled/set on" "ha_claude/jobs/price/enabled/set ON " \
              "ha_claude/jobs/price/enabled/set TRUE" "ha_claude/jobs/price/enabled/set" \
              "ha_claude/jobs/Price/enabled/set ON" "ha_claude/jobs/../enabled/set ON" \
              "ha_claude/jobs/price/x/set ON" "ha_claude/jobs/none/enabled/set ON"; do
    mqtt_on_switch "$line"
  done
  cmp "$BATS_TEST_TMPDIR/before" "$HC_JOBS/price.json"
  [ ! -e "$HC_JOBS/none.json" ]
  [ ! -s "$PUB/all" ]
}

@test "the switch turns on no 11th job, and turns off any" {
  load_mqtt
  mqtt_config
  for n in a b c d e f g h i j; do job_file "j$n"; done
  job_file price '.enabled = false'
  mqtt_on_switch "ha_claude/jobs/price/enabled/set ON"
  [ "$(jq -r .enabled "$HC_JOBS/price.json")" = false ]
  mqtt_on_switch "ha_claude/jobs/ja/enabled/set OFF"
  [ "$(jq -r .enabled "$HC_JOBS/ja.json")" = false ]
  mqtt_on_switch "ha_claude/jobs/price/enabled/set ON"
  [ "$(jq -r .enabled "$HC_JOBS/price.json")" = true ]
}

@test "the switch does not touch a link or a file that is not JSON" {
  load_mqtt
  mqtt_config
  printf 'not json' > "$HC_JOBS/bad.json"
  mqtt_on_switch "ha_claude/jobs/bad/enabled/set OFF"
  [ "$(cat "$HC_JOBS/bad.json")" = "not json" ]
  job_file real
  mv "$HC_JOBS/real.json" "$BATS_TEST_TMPDIR/real.json"
  ln -s "$BATS_TEST_TMPDIR/real.json" "$HC_JOBS/link.json"
  mqtt_on_switch "ha_claude/jobs/link/enabled/set OFF"
  [ -L "$HC_JOBS/link.json" ]
  [ "$(jq -r .enabled "$BATS_TEST_TMPDIR/real.json")" = true ]
}

@test "a condition met raises ha_claude_job_notify once, with the job and the finding, from a file" {
  load_mqtt
  mqtt_config
  job_file price
  jq -n '{first_seen: "2026-11-18", status: "ok", last_run: 100, notify: true, notify_rose: true,
          finding: "Lowest 299\u0007 kr"}' > "$HC_JOB_STATE/price.json"
  jobs_on_change price
  grep -q "/events/ha_claude_job_notify" "$SENT/args"
  [ "$(jq -c . "$SENT/bodies")" = '{"job":"price","finding":"Lowest 299 kr"}' ]
  run grep "299" "$SENT/args"
  [ "$status" -eq 1 ]
  jobs_on_change price
  [ "$(grep -c ha_claude_job_notify "$SENT/args")" -eq 1 ]
  jq '.last_run = 200 | .last_end = 210' "$HC_JOB_STATE/price.json" > "$BATS_TEST_TMPDIR/s" && cp "$BATS_TEST_TMPDIR/s" "$HC_JOB_STATE/price.json"
  jobs_on_change price
  [ "$(grep -c ha_claude_job_notify "$SENT/args")" -eq 2 ]
}

@test "notify that did not rise raises nothing" {
  load_mqtt
  mqtt_config
  job_file price
  jq -n '{first_seen: "2026-11-18", status: "ok", last_run: 100, notify: true, notify_rose: false}' > "$HC_JOB_STATE/price.json"
  jobs_on_change price
  run grep ha_claude_job_notify "$SENT/args"
  [ "$status" -eq 1 ]
}

@test "the listener hands each switch message on, and runs again when the client ends" {
  load_mqtt
  mqtt_config
  COUNT="$BATS_TEST_TMPDIR/subs"
  mosquitto_sub() { echo sub >> "$COUNT"; printf 'ha_claude/jobs/price/enabled/set OFF\n'; }
  mqtt_on_switch() { echo "$1" >> "$BATS_TEST_TMPDIR/got"; }
  HC_MQTT_RETRY=0.2 mqtt_listen_start
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ "$(wc -l < "$COUNT" 2>/dev/null || echo 0)" -ge 2 ] && break
    sleep 0.5
  done
  mqtt_listen_stop
  [ "$(wc -l < "$COUNT")" -ge 2 ]
  grep -qx "ha_claude/jobs/price/enabled/set OFF" "$BATS_TEST_TMPDIR/got"
  pid="$(cat "$HC_STATE/mqtt-listen.pid" 2>/dev/null || true)"
  [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null
}

@test "the add-on asks for the MQTT service and installs its clients" {
  grep -qx 'services:' "$BATS_TEST_DIRNAME/../ha-claude/config.yaml"
  grep -qx '  - mqtt:want' "$BATS_TEST_DIRNAME/../ha-claude/config.yaml"
  grep -q 'mosquitto-clients' "$BATS_TEST_DIRNAME/../ha-claude/Dockerfile"
  grep -q ' jobs fixed mqtt commands; do' "$BATS_TEST_DIRNAME/../ha-claude/rootfs/usr/local/bin/addon-run"
  grep -qx '  mqtt_listen_stop' "$BATS_TEST_DIRNAME/../ha-claude/rootfs/usr/local/bin/addon-run"
}

@test "a name with a hyphen is written with an underscore in the IDs, and kept in the topics of its own" {
  load_mqtt
  mqtt_config
  # A job name holds no underscore, so two names never meet in one ID.
  run job_name_ok a_b
  [ "$status" -eq 1 ]
  job_file my-job
  mqtt_publish_job my-job
  cfg="homeassistant/sensor/ha_claude_job_my_job_status/config"
  [ "$(msg "$cfg" | jq -r .unique_id)" = ha_claude_job_my_job_status ]
  [ "$(msg "$cfg" | jq -r .default_entity_id)" = sensor.ha_claude_job_my_job_status ]
  [ "$(msg "$cfg" | jq -r .state_topic)" = ha_claude/jobs/my-job/state ]
  [ "$(msg homeassistant/switch/ha_claude_job_my_job_enabled/config | jq -r .command_topic)" = ha_claude/jobs/my-job/enabled/set ]
  run grep "ha_claude_job_my-job" "$PUB/all"
  [ "$status" -eq 1 ]
  : > "$PUB/all"
  rm "$HC_JOBS/my-job.json"
  jobs_on_change my-job
  grep -q $'\t'homeassistant/switch/ha_claude_job_my_job_enabled/config'$' "$PUB/all"
  grep -q $'\t'ha_claude/jobs/my-job/state'$' "$PUB/all"
}

# notifies - how many ha_claude_job_notify events were sent.
notifies() { grep -c ha_claude_job_notify "$SENT/args" 2>/dev/null || true; }

@test "a rise is told once: not again when the next run starts, nor when that run fails" {
  load_mqtt
  mqtt_config
  job_file price
  put() { jq -n "$1" > "$HC_JOB_STATE/price.json"; jobs_on_change price; }
  put '{first_seen: "2026-11-18", status: "ok", last_run: 100, last_end: 110, notify: true, notify_rose: true, finding: "f"}'
  [ "$(notifies)" -eq 1 ]
  put '{first_seen: "2026-11-18", status: "running", last_run: 200, last_end: 110, notify: true, notify_rose: true, finding: "f"}'
  [ "$(notifies)" -eq 1 ]
  put '{first_seen: "2026-11-18", status: "failed", last_run: 200, last_end: 210, notify: true, notify_rose: false, finding: "f"}'
  [ "$(notifies)" -eq 1 ]
  put '{first_seen: "2026-11-18", status: "ok", last_run: 300, last_end: 310, notify: true, notify_rose: true, finding: "f"}'
  [ "$(notifies)" -eq 2 ]
}

@test "a run's start clears notify_rose" {
  load_mqtt
  mkdir -p "$HC_WORKSPACE/.claude/agents"; touch "$HC_WORKSPACE/.claude/agents/job-web.md"
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexec sleep 30\n' > "$BATS_TEST_TMPDIR/bin/claude"; chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export HC_CLAUDE_BIN="$BATS_TEST_TMPDIR/bin/claude"
  mqtt_config
  job_file price
  # first_seen is today: a fixed date would let the 28-day limit on a job's end
  # make the job invalid, and the run would never start.
  jq -n --arg today "$TODAY" '{first_seen: $today, status: "ok", last_run: 100, last_end: 110, notify: true, notify_rose: true}' > "$HC_JOB_STATE/price.json"
  jobs_tick
  [ "$(jq -r .status "$HC_JOB_STATE/price.json")" = running ]
  [ "$(jq -r .notify_rose "$HC_JOB_STATE/price.json")" = false ]
}

@test "a removal the broker did not take keeps the job listed, and the next tick tries again" {
  load_mqtt
  mqtt_config
  job_file price
  mqtt_publish_job price
  rm "$HC_JOBS/price.json"
  touch "$MQTT_DOWN"
  jobs_on_change price
  grep -qx price "$HC_JOB_STATE/published"
  rm "$MQTT_DOWN"
  : > "$PUB/all"
  jobs_tick
  grep -q $'\t'homeassistant/switch/ha_claude_job_price_enabled/config'$' "$PUB/all"
  run grep -x price "$HC_JOB_STATE/published"
  [ "$status" -eq 1 ]
}

@test "a job whose file could not be moved to ended keeps its state and is not told as gone" {
  load_mqtt
  mqtt_config
  job_file price ".created = \"$(days_after "$TODAY" -3)\" | .end = \"$(days_after "$TODAY" -1)\""
  jq -n --arg d "$(days_after "$TODAY" -3)" '{first_seen: $d, status: "ok"}' > "$HC_JOB_STATE/price.json"
  as_claude() { [[ " $* " == *" mv "* ]] && return 1; "$@"; }
  : > "$PUB/all"
  jobs_tick
  [ -e "$HC_JOB_STATE/price.json" ]
  [ -e "$HC_JOBS/price.json" ]
  run grep "ha_claude_job_price" "$PUB/all"
  [ "$status" -eq 1 ]
  unset -f as_claude; load_lib env
  jobs_tick
  [ -e "$HC_JOBS/ended/price.json" ]
  [ ! -e "$HC_JOB_STATE/price.json" ]
}

@test "two publishes of one job at once never send an empty or missing config" {
  load_mqtt
  mqtt_config
  job_file price
  export MQTT_DELAY=0.2
  mqtt_publish_job price & a=$!
  mqtt_publish_job price & b=$!
  wait "$a" "$b"
  [ "$(grep -c $'\t'homeassistant/ "$PUB/all")" -eq 12 ]
  run awk -F '\t' '$4 ~ /^homeassistant\// && $3 == 0' "$PUB/all"
  [ -z "$output" ]
  [ "$(grep -c $'\t'ha_claude/jobs/price/state'$' "$PUB/all")" -eq 2 ]
  [ "$(grep -cx price "$HC_JOB_STATE/published")" -eq 1 ]
}

@test "a tick reads at most 32 job files, the first seen first, and says so once" {
  load_mqtt
  BROKER=""
  for i in $(seq 10 49); do job_file "j$i" '.enabled = false'; done
  jobs_tick 2> "$BATS_TEST_TMPDIR/err"
  [ "$(ls "$HC_JOB_STATE"/*.json | wc -l | tr -d ' ')" -eq 32 ]
  [ -e "$HC_JOB_STATE/j41.json" ]
  [ ! -e "$HC_JOB_STATE/j42.json" ]
  [ "$(grep -c "only the first 32" "$BATS_TEST_TMPDIR/err")" -eq 1 ]
}

@test "a publish under the time limit: a broker that hangs costs the limit, and that tick starts no job" {
  load_mqtt
  mkdir -p "$HC_WORKSPACE/.claude/agents"; touch "$HC_WORKSPACE/.claude/agents/job-web.md"
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/claude"; chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export HC_CLAUDE_BIN="$BATS_TEST_TMPDIR/bin/claude" HC_MQTT_WAIT=1
  mqtt_config
  job_file price
  export MQTT_DELAY=20
  started=$SECONDS
  jobs_tick
  (( SECONDS - started < 20 ))
  [ ! -e "$HC_JOB_STATE/price.pid" ]
  [ "$(jq -r .status "$HC_JOB_STATE/price.json")" != running ]
  export MQTT_DELAY=0
  jobs_tick
  [ -e "$HC_JOB_STATE/price.pid" ]
  jobs_wait_idle
}

@test "a publish that fails makes that tick start no job" {
  load_mqtt
  mkdir -p "$HC_WORKSPACE/.claude/agents"; touch "$HC_WORKSPACE/.claude/agents/job-web.md"
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/claude"; chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export HC_CLAUDE_BIN="$BATS_TEST_TMPDIR/bin/claude"
  mqtt_config
  job_file price
  touch "$MQTT_DOWN"
  jobs_tick 2> "$BATS_TEST_TMPDIR/err"
  [ ! -e "$HC_JOB_STATE/price.pid" ]
  grep -q "the broker did not answer" "$BATS_TEST_TMPDIR/err"
  rm "$MQTT_DOWN"
  jobs_tick
  [ -e "$HC_JOB_STATE/price.pid" ]
  jobs_wait_idle
}

@test "at start a listener PID file left from before is removed, and a new listener starts" {
  load_mqtt
  echo "$$" > "$HC_STATE/mqtt-listen.pid"
  jobs_startup
  [ ! -e "$HC_STATE/mqtt-listen.pid" ]
  mqtt_config
  mosquitto_sub() { sleep 30; }
  mqtt_listen_start
  [ "$(cat "$HC_STATE/mqtt-listen.pid")" != "$$" ]
  kill -0 "$$"
}

@test "a fixed job is published as the same six entities, with run_by and no type" {
  load_mqtt
  mqtt_config
  fixed_job alpha-run
  job_file price
  mqtt_publish_job alpha-run
  mqtt_publish_job price
  for e in sensor/ha_claude_job_alpha_run_status sensor/ha_claude_job_alpha_run_next_run \
           sensor/ha_claude_job_alpha_run_last_run sensor/ha_claude_job_alpha_run_finding \
           binary_sensor/ha_claude_job_alpha_run_notify switch/ha_claude_job_alpha_run_enabled; do
    [ "$(msg "homeassistant/$e/config" | jq -r '.state_topic')" = "ha_claude/jobs/alpha-run/state" ]
  done
  state="$(msg ha_claude/jobs/alpha-run/state)"
  [ "$(jq -r .run_by <<<"$state")" = automation ]
  [ "$(jq -c .type <<<"$state")" = null ]
  [ "$(jq -r .enabled <<<"$state")" = ON ]
  [ "$(jq -c .run_by <<<"$(msg ha_claude/jobs/price/state)")" = null ]
  tmpl="$(msg homeassistant/sensor/ha_claude_job_alpha_run_status/config | jq -r .json_attributes_template)"
  [[ "$tmpl" == *"value_json.run_by"* ]]
}

@test "a fixed job's calls come from results/fixed, not results/jobs" {
  load_mqtt
  mqtt_config
  fixed_job alpha-run
  mkdir -p "$HC_RESULTS/fixed" "$HC_JOB_RESULTS"
  printf '{"tool":"Read","input":{"file_path":"/x"}}\n' > "$HC_RESULTS/fixed/alpha-run.log.jsonl"
  printf '{"tool":"WebFetch","input":{}}\n' > "$HC_JOB_RESULTS/alpha-run.log.jsonl"
  mqtt_publish_job alpha-run
  [ "$(msg ha_claude/jobs/alpha-run/state | jq -r '.calls[0].tool')" = Read ]
  [ "$(msg ha_claude/jobs/alpha-run/state | jq '.calls | length')" = 1 ]
}

@test "the switch turns a fixed job on with 10 chat jobs enabled" {
  load_mqtt
  mqtt_config
  for n in a b c d e f g h i j; do job_file "j$n"; done
  fixed_job alpha-run
  jq '.enabled = false' "$HC_JOBS/alpha-run.json" > "$BATS_TEST_TMPDIR/f" && cp "$BATS_TEST_TMPDIR/f" "$HC_JOBS/alpha-run.json"
  mqtt_on_switch "ha_claude/jobs/alpha-run/enabled/set ON"
  [ "$(jq -r .enabled "$HC_JOBS/alpha-run.json")" = true ]
  [ "$(msg ha_claude/jobs/alpha-run/state | jq -r .enabled)" = ON ]
  [ "$(jq -r .agent "$HC_JOBS/alpha-run.json")" = alpha-run ]
}

@test "a switch message waits while the placing holds the lock, and the placing's file is not lost" {
  load_mqtt
  mqtt_config
  fixed_job alpha-run
  # The placing, as a stand-in: under the lock it reads the placed file,
  # takes a second, then writes it back with a new task. A switch that did
  # not wait would be written over.
  placing() { local cur; cur="$(cat "$HC_JOBS/alpha-run.json")"; sleep 1; jq -c '.task = "New."' <<<"$cur" > "$HC_JOBS/alpha-run.json.p"; mv "$HC_JOBS/alpha-run.json.p" "$HC_JOBS/alpha-run.json"; }
  _fixed_locked placing &
  holder=$!
  sleep 0.3
  mqtt_on_switch "ha_claude/jobs/alpha-run/enabled/set OFF"
  wait "$holder"
  [ "$(jq -r .task "$HC_JOBS/alpha-run.json")" = "New." ]
  [ "$(jq -r .enabled "$HC_JOBS/alpha-run.json")" = false ]
}

@test "type is derived from the agent: web for job-web, and null for a repo file, by its origin" {
  load_mqtt
  mqtt_config
  job_file price
  job_file other '.agent = "job-private"'
  job_file old 'del(.agent) | . + {type: "web"}'
  # A repo file whose agent is job-web is still a repo file.
  fixed_job job-web
  for n in price other old job-web; do mqtt_publish_job "$n"; done
  [ "$(jq -c .type <<<"$(msg ha_claude/jobs/price/state)")" = '"web"' ]
  [ "$(jq -c .type <<<"$(msg ha_claude/jobs/other/state)")" = '"private"' ]
  [ "$(jq -c .type <<<"$(msg ha_claude/jobs/old/state)")" = null ]
  [ "$(jq -c .type <<<"$(msg ha_claude/jobs/job-web/state)")" = null ]
}

@test "a job file's description is published and is an attribute of the status sensor" {
  load_mqtt
  mqtt_config
  fixed_job alpha-run
  jq -c '.description = "What it does."' "$HC_JOBS/alpha-run.json" > "$BATS_TEST_TMPDIR/d" && mv "$BATS_TEST_TMPDIR/d" "$HC_JOBS/alpha-run.json"
  job_file price
  mqtt_publish_job alpha-run
  mqtt_publish_job price
  [ "$(jq -r .description <<<"$(msg ha_claude/jobs/alpha-run/state)")" = "What it does." ]
  [ "$(jq -c .description <<<"$(msg ha_claude/jobs/price/state)")" = null ]
  tmpl="$(msg homeassistant/sensor/ha_claude_job_alpha_run_status/config | jq -r .json_attributes_template)"
  [[ "$tmpl" == *"value_json.description"* ]]
}

@test "a dropped request shows in the status's error until the next run, and request is an attribute" {
  load_mqtt
  mqtt_config
  job_file price
  _job_update price '.status = "ok" | .error = null | .last_run = 100 | .request = {at: 200, outcome: "dropped", reason: "parallel"}'
  mqtt_publish_job price
  state="$(msg ha_claude/jobs/price/state)"
  [ "$(jq -r .status <<<"$state")" = ok ]
  [ "$(jq -r .error <<<"$state")" = "dropped: parallel" ]
  [ "$(jq -r .request.outcome <<<"$state")" = dropped ]
  [ "$(jq -r .request.at <<<"$state")" = "1970-01-01T00:03:20Z" ]
  msg homeassistant/sensor/ha_claude_job_price_status/config | jq -r .json_attributes_template | grep -qF '"request": value_json.request'
  # The next run clears it; the state's own error wins.
  _job_update price '.last_run = 300'
  mqtt_publish_job price
  [ "$(msg ha_claude/jobs/price/state | jq -r .error)" = null ]
  _job_update price '.last_run = 100 | .error = "agent"'
  mqtt_publish_job price
  [ "$(msg ha_claude/jobs/price/state | jq -r .error)" = agent ]
  # A started request shows nothing in error.
  _job_update price '.error = null | .request.outcome = "started" | .request.reason = null'
  mqtt_publish_job price
  [ "$(msg ha_claude/jobs/price/state | jq -r .error)" = null ]
}
