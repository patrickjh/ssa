#!/bin/sh
# restartssa.sh — experiment: restart at the context ceiling.
# Help is README.md. Flags are -v, -y, and -m. No -h.

set -u

# Users can set
SSA_EXTRA="${SSA_EXTRA:-}"
SSA_FLAGS="${SSA_FLAGS:-}"
SSA_JSON="${SSA_JSON:-}"
SSA_KEY="${SSA_KEY:-}"
SSA_LIMIT="${SSA_LIMIT:-400000}"
SSA_LOGS="${SSA_LOGS:-${TMPDIR:-/tmp}}"
SSA_MODEL="${SSA_MODEL:-}"
SSA_PORT="${SSA_PORT:-}"
SSA_PROMPTS="${SSA_PROMPTS:-20}"
SSA_REASONING="${SSA_REASONING:-none}"
SSA_URL="${SSA_URL:-}"
SSA_VERBOSE="${SSA_VERBOSE:-0}"
SSA_WAIT="${SSA_WAIT:-240}"
SSA_YES="${SSA_YES:-0}"

# Internal
unset PID
ACTION_EXIT=0
ACTION_OUTPUT=""
ANSWER=""
COMMAND=""
CURL_RESPONSE=""
FINISH_REQUESTED=0
JQ_BINARY_FLAG=""
LOG_FILE=""
LOOP_STATUS=""
MENU=""
PID=$$
PROMPT_COUNTER=0
READER_PID=""
REPLY=""
REQUEST_MODEL=""
RESTART_REQUESTED=0
RESTARTING=0
SERVER_PID=""
SERVER_PORT=""
SERVER_TEXT=""
SERVER_URL=""
START_TIME=""
STDIN_TEXT=""
TASK=""
TRY=0
UPDATED_LOG=""
WAIT_START=""

PROMPT='A user is asking you to use POSIX sh to help with a task.
Your responses may be sent directly to sh -c so reply with a script only.
You may work on this task over multiple turns in an agentic loop.
After we run the script you reply with, the next user message is the output
of running that script along with the exit code, the context used, and
the prompt count so you can see the results.
The loop continues until you call finish.
Use the "finish" command when the task is done.
If you leave finish out, the run keeps going
and uses the remaining prompts.

Put reasoning in # comments.
No markdown fences, no thinking tags.
If the task is not clear use the "ask" command to ask the user questions.
If the task can be done by printing, print.
Create or change a file only when the task needs that file.
Create a new file with a quoted heredoc.
Change an existing file with the "edit" command.

We have added a few commands to make this easier.

The "edit" command is a search and replace tool to change an existing file.

Syntax:
edit -f PATH -s SEARCH -r REPLACE

SEARCH must be non-empty and match text in the file exactly once,
as exact text. REPLACE may be empty, which deletes SEARCH in the file.
Quote SEARCH and REPLACE so the shell keeps each as one word.
Example:

# reasoning: edit the hello.txt file
edit -f hello.txt -s "hello" -r "hello
world"

The "ask" command asks the user one question and waits for a response.
It prints the question and the answer on stdout:
ask question: ...
ask answer: ...
The answer shows up on the next turn.
Use ask when a needed fact is missing.
Quote the question so the shell keeps it as one word.

Example:

# reasoning: the task did not name the file
ask "Which file should I change?"

To send text to the user, just write to stdout.

Example:

# reasoning: say what this script is doing
echo "looking at files"

The "finish" command is the only way to stop the agent loop
when the task is done. Call it when the work is done.
If you skip it, the next turn runs even after a successful script.
You can chain this with other commands to only exit on success.

Example:

# reasoning: the file is ready
cat hello.txt && finish

The "restart" command clears the loop. The next turn is the task
again, and the run is restarting. Write anything you still need
to a file first. Call restart when context is high.
restart stops the rest of the script.

Example:

# reasoning: context is high, state is in notes.txt
restart'

# Send every turn. SSA_LIMIT is the restart ceiling, not a
# sliding window. Budget 0 means no ceiling.
CONTEXT_WINDOW_JQ='
$extra + $request + {model: $model, messages: .messages}
'

EDIT_FUNCTION=$(cat <<'EOF'
edit() (
    set -u

    FILE=""
    SEARCH=""
    REPLACE=""
    REPLACE_SET=0
    JQ_BINARY_FLAG=""
    RESULT=""
    STATUS=""

    while [ $# -gt 0 ]; do
        case $1 in
            -f)
                shift
                [ $# -gt 0 ] || {
                    printf '%s\n' "edit: -f needs a file" >&2
                    exit 1
                }
                FILE=$1
                ;;
            -s)
                shift
                [ $# -gt 0 ] || {
                    printf '%s\n' "edit: -s needs a search string" >&2
                    exit 1
                }
                SEARCH=$1
                ;;
            -r)
                shift
                [ $# -gt 0 ] || {
                    printf '%s\n' "edit: -r needs a replace string" >&2
                    exit 1
                }
                REPLACE=$1
                REPLACE_SET=1
                ;;
            --) shift; break ;;
            -*)
                printf '%s\n' "edit: unknown flag $1" >&2
                exit 1
                ;;
            *)
                printf '%s\n' "edit: unexpected argument $1" >&2
                exit 1
                ;;
        esac
        shift
    done

    if [ $# -gt 0 ]; then
        printf '%s\n' "edit: unexpected argument $1" >&2
        exit 1
    fi
    if [ -z "$FILE" ]; then
        printf '%s\n' "edit: -f needs a file" >&2
        exit 1
    fi
    if [ -z "$SEARCH" ]; then
        printf '%s\n' "edit: -s needs a search string" >&2
        exit 1
    fi
    if [ "$REPLACE_SET" != 1 ]; then
        printf '%s\n' "edit: -r needs a replace string" >&2
        exit 1
    fi
    if [ ! -f "$FILE" ]; then
        printf '%s\n' "edit: $FILE: cannot read file" >&2
        exit 1
    fi

    command -v jq >/dev/null 2>&1 || {
        printf '%s\n' "edit: jq not found on PATH" >&2
        exit 1
    }
    if jq -b -n '""' >/dev/null 2>&1; then
        JQ_BINARY_FLAG="-b"
    fi

    # A final dot keeps the file trailing newlines through the shell.
    # shellcheck disable=SC2086
    RESULT=$(jq $JQ_BINARY_FLAG -n -rj \
        --rawfile file "$FILE" \
        --arg old "$SEARCH" \
        --arg new "$REPLACE" \
        '
        ($file | split($old)) as $parts
        | if ($parts | length) == 2 then
            "ok\n" + $parts[0] + $new + $parts[1] + "."
          else
            "err\nsearch matched \($parts | length - 1) times (need 1)"
          end
        ' 2>&1) || {
        if [ -n "$RESULT" ]; then
            printf '%s\n' "edit: $FILE: $RESULT" >&2
        else
            printf '%s\n' "edit: $FILE: edit command failed" >&2
        fi
        exit 1
    }

    STATUS=$(printf '%s\n' "$RESULT" | sed -n '1p')
    if [ "$STATUS" = ok ]; then
        # ${BODY%.} drops the final dot that kept trailing newlines.
        BODY=$(printf '%s\n' "$RESULT" | sed '1d')
        if ! printf '%s' "${BODY%.}" >"$FILE"; then
            printf '%s\n' "edit: $FILE: cannot write file" >&2
            exit 1
        fi
        printf '%s\n' "edited file: $FILE"
        exit 0
    fi
    if [ "$STATUS" = err ]; then
        printf '%s\n' "edit: $FILE: $(printf '%s\n' "$RESULT" | sed '1d')" >&2
        exit 1
    fi
    printf '%s\n' "edit: $FILE: $RESULT" >&2
    exit 1
)
EOF
)

ASK_FUNCTION=$(cat <<'EOF'
ask() (
    set -u

    ANSWER=""
    NO_ANSWER="ask: no terminal, so the user cannot answer.
Pick a usual form and continue."
    QUESTION=""

    clean_line() {
        printf '%s' "$1" | tr '\n' '?' |
            sed -e "s/$(printf '\r')/\\\\r/g" |
            sed -e "s/$(printf '\033')/\\\\e/g" |
            sed -e "s/[^[:print:]$(printf '\t')]/?/g"
    }

    if [ $# -lt 1 ]; then
        printf '%s\n' "ask: needs a question" >&2
        exit 1
    fi
    QUESTION="$*"
    if [ -z "$QUESTION" ]; then
        printf '%s\n' "ask: needs a question" >&2
        exit 1
    fi
    QUESTION=$(clean_line "$QUESTION") || exit 1
    if ! ( exec </dev/tty >/dev/tty ) 2>/dev/null; then
        printf '%s\n' "$NO_ANSWER" >&2
        exit 1
    fi
    printf '%s\n' "$QUESTION" >/dev/tty || {
        printf '%s\n' "$NO_ANSWER" >&2
        exit 1
    }
    IFS= read -r ANSWER </dev/tty || {
        printf '%s\n' "$NO_ANSWER" >&2
        exit 1
    }
    ANSWER=$(clean_line "$ANSWER") || exit 1
    if [ -z "$ANSWER" ]; then
        ANSWER="The user sent no text."
    fi
    printf 'ask question: %s\n' "$QUESTION"
    printf 'ask answer: %s\n' "$ANSWER"
)
EOF
)

FINISH_FUNCTION="finish() {
    kill -USR2 $PID || exit 1
    exit 0
}"

RESTART_FUNCTION="restart() {
    kill -USR1 $PID || exit 1
    exit 0
}"

main() {
    trap 'FINISH_REQUESTED=1' USR2
    trap 'RESTART_REQUESTED=1' USR1
    trap 'stop_server; exit 129' HUP
    trap 'stop_server; exit 130' INT
    trap 'stop_server; exit 143' TERM
    read_command_line "$@"
    check_can_run
    setup_jq_binary_flag
    setup_log
    choose_model
    read_standard_input
    setup_run
    run_turns
    stop_server
    finish_run
}

read_command_line() {
    while [ $# -gt 0 ]; do
        case $1 in
            -v) SSA_VERBOSE=1 ;;
            -y) SSA_YES=1 ;;
            -m) shift
                [ -n "${1:-}" ] || die "-m needs a model"
                SSA_MODEL=$1
                ;;
            --) shift; break ;;
            -*) die "unknown flag $1" ;;
            *) break ;;
        esac
        shift
    done
    TASK="$*"
}

check_can_run() {
    [ -n "$TASK" ] || die "task not found on CLI"
    check_number "$SSA_LIMIT" "SSA_LIMIT"
    check_number "$SSA_PROMPTS" "SSA_PROMPTS"
    check_zero_or_one "$SSA_VERBOSE" "SSA_VERBOSE"
    check_zero_or_one "$SSA_YES" "SSA_YES"
    [ -n "$SSA_REASONING" ] || die "invalid SSA_REASONING"
    check_log_folder
    [ -n "$SSA_MODEL" ] || die "SSA_MODEL not set"
    check_commands
    check_jq_rawfile
    check_json
    check_terminal
}

check_zero_or_one() {
    if [ "$1" != 0 ] && [ "$1" != 1 ]; then die "$2 must be 0 or 1"; fi
}

check_log_folder() {
    if [ ! -d "$SSA_LOGS" ] || [ ! -w "$SSA_LOGS" ]; then
        die "SSA_LOGS must be a writable directory"
    fi
}

check_commands() {
    for COMMAND in cat curl date grep jq od rm sed tr
    do
        command -v "$COMMAND" >/dev/null 2>&1 ||
            die "$COMMAND not found on PATH"
    done
}

check_jq_rawfile() {
    jq -n --rawfile unused /dev/null '""' >/dev/null 2>&1 ||
        die "jq --rawfile not supported"
}

check_json() {
    if [ -z "$SSA_JSON" ]; then return; fi
    printf '%s' "$SSA_JSON" | jq -e 'type == "object"' >/dev/null 2>&1 ||
        die "SSA_JSON must be a JSON object"
}

check_terminal() {
    if ( exec </dev/tty ) 2>/dev/null; then return; fi
    if [ "$SSA_YES" = 0 ]; then die "need /dev/tty or set SSA_YES=1"; fi
}

setup_jq_binary_flag() {
    # Some jq builds write CRLF unless -b (binary stdout) is set.
    # jq 1.6 and older lack -b, so only use it when it works.
    JQ_BINARY_FLAG=""
    if jq -b -n '""' >/dev/null 2>&1; then
        JQ_BINARY_FLAG="-b"
    fi
}

setup_log() {
    START_TIME=$(date '+%Y-%m-%d_%H.%M.%S')
    LOG_FILE="${SSA_LOGS}/${START_TIME}.${PID}.json"
    # shellcheck disable=SC2086
    ( umask 077; set -C
      jq $JQ_BINARY_FLAG -n \
          --arg time "$START_TIME" \
          --arg directory "$(pwd)" \
          --arg url "$SSA_URL" \
          --arg task "$TASK" \
          '{time:$time, directory:$directory, url:$url, task:$task,
            context:"", status:"running", settings:"",
            server:"", messages:[], turns:[]}' >"$LOG_FILE" ) || {
        rm -f "$LOG_FILE"
        LOG_FILE=""
        die "cannot write log"
    }
}

choose_model() {
    if [ -f "$SSA_MODEL" ]; then
        use_local_model
    else
        use_cloud_model
    fi
}

use_local_model() {
    check_local_commands
    check_number "$SSA_WAIT" "SSA_WAIT"
    choose_port
    REQUEST_MODEL=local
    SSA_URL="${SERVER_URL}/v1/chat/completions"
    save_log --arg url "$SSA_URL" '.url = $url'
    start_server
}

check_local_commands() {
    for COMMAND in cat llama-server sleep tee
    do
        command -v "$COMMAND" >/dev/null 2>&1 ||
            die "$COMMAND not found on PATH"
    done
}

check_number() {
    case $1 in
        0) ;;
        0?*|''|*[!0-9]*) die "invalid $2" ;;
    esac
}

choose_port() {
    if [ -n "$SSA_PORT" ]; then
        use_requested_port
    else
        pick_free_port
    fi
}

use_requested_port() {
    check_port_number
    SERVER_PORT=$SSA_PORT
    SERVER_URL="http://127.0.0.1:${SERVER_PORT}"
    if server_answers; then die "SSA_PORT is in use"; fi
}

check_port_number() {
    case $SSA_PORT in *[!0-9]*) die "invalid SSA_PORT" ;; esac
    if [ "$SSA_PORT" -lt 1 ] || [ "$SSA_PORT" -gt 65535 ]; then
        die "invalid SSA_PORT"
    fi
}

pick_free_port() {
    TRY=0
    while [ "$TRY" -lt 10 ]; do
        SERVER_PORT=$((20000 + PID % 10000 + TRY))
        SERVER_URL="http://127.0.0.1:${SERVER_PORT}"
        if ! server_answers; then return; fi
        TRY=$((TRY + 1))
    done
    die "no free port"
}

start_server() {
    verbose "model file: $SSA_MODEL"
    verbose "server: $SERVER_URL"
    launch_server
    wait_for_server
}

launch_server() {
    set -f
    {
        llama-server \
            --model "$SSA_MODEL" \
            --alias local \
            --host 127.0.0.1 \
            --port "$SERVER_PORT" \
            $SSA_FLAGS 2>&1 &
        try_save_log --arg pid "$!" '.server_pid = $pid' || :
        wait
    } | save_server_text &
    set +f
    READER_PID=$!
}

save_server_text() {
    if [ "$SSA_VERBOSE" = 1 ]; then
        SERVER_TEXT=$(tee /dev/stderr) || :
    else
        SERVER_TEXT=$(cat) || :
    fi
    try_save_log --arg server "$SERVER_TEXT" \
        '.server = $server | del(.server_pid)' || :
}

wait_for_server() {
    WAIT_START=$(date +%s) || die "cannot read time"
    while :; do
        if [ -z "$SERVER_PID" ]; then
            read_server_pid
        elif ! kill -0 "$SERVER_PID" 2>/dev/null; then
            die "llama-server exited"
        elif server_answers; then
            verbose "server is up"
            return
        fi
        if [ $(( $(date +%s) - WAIT_START )) -ge "$SSA_WAIT" ]; then
            die "llama-server did not answer in $SSA_WAIT seconds." \
                "Raise SSA_WAIT to fix."
        fi
        sleep 1
    done
}

server_answers() {
    curl -sf -o /dev/null --max-time 2 "$SERVER_URL/health"
}

use_cloud_model() {
    [ -n "$SSA_URL" ] || die "SSA_URL not set"
    REQUEST_MODEL=$SSA_MODEL
}

read_standard_input() {
    STDIN_TEXT=""
    if [ -t 0 ]; then return; fi
    STDIN_TEXT=$(tr -d '\000') || die "cannot read stdin"
}

setup_run() {
    log_settings
    verbose "start: $REQUEST_MODEL at $SSA_URL"
    verbose "log file: $LOG_FILE"
    setup_messages
}

log_settings() {
    save_log --arg settings "$(printf '%s\n' \
        "SSA_EXTRA=$SSA_EXTRA" \
        "SSA_FLAGS=$SSA_FLAGS" \
        "SSA_JSON=$SSA_JSON" \
        "SSA_LIMIT=$SSA_LIMIT" \
        "SSA_LOGS=$SSA_LOGS" \
        "SSA_MODEL=$SSA_MODEL" \
        "SSA_PORT=$SSA_PORT" \
        "SSA_PROMPTS=$SSA_PROMPTS" \
        "SSA_REASONING=$SSA_REASONING" \
        "SSA_URL=$SSA_URL" \
        "SSA_VERBOSE=$SSA_VERBOSE" \
        "SSA_WAIT=$SSA_WAIT" \
        "SSA_YES=$SSA_YES")" \
        '.settings = $settings'
}

setup_messages() {
    # shellcheck disable=SC2086
    UPDATED_LOG=$(build_system_prompt |
        jq $JQ_BINARY_FLAG -Rs \
            --arg user "$(build_context)" \
            --slurpfile log "$LOG_FILE" \
            '. as $text | $log[0] | .context = $user | .messages = [
                 {role:"system", content:$text},
                 {role:"user", content:$user}]') ||
        die "cannot write chat messages"
    commit_log || die "cannot write chat messages"
}

build_system_prompt() {
    printf '%s\n\n' "$PROMPT"
    if [ -n "$SSA_EXTRA" ]; then printf '%s\n\n' "$SSA_EXTRA"; fi
}

build_context() {
    printf 'The task for this run:\n%s\n\n' "$TASK"
    if [ "$RESTARTING" = 1 ]; then
        printf '%s\n\n' "The run is restarting."
    fi
    printf 'Operating system: %s\n' \
        "$(uname -srm 2>/dev/null || printf '%s' unknown)"
    printf 'Directory: %s\n' "$(pwd)"
    if [ "$RESTARTING" = 0 ] && [ -n "$STDIN_TEXT" ]; then
        printf '\n%s\n' "$STDIN_TEXT"
    fi
}

run_turns() {
    while :; do
        if over_context_limit; then
            restart_loop
        fi
        PROMPT_COUNTER=$((PROMPT_COUNTER + 1))
        verbose "prompt $PROMPT_COUNTER"
        if over_prompt_limit; then
            LOOP_STATUS="hit max"
            return
        fi
        call_model
        dispatch_reply
        if [ "$LOOP_STATUS" = done ] || [ "$LOOP_STATUS" = quit ]; then
            return
        fi
    done
}

over_context_limit() {
    if [ "$SSA_LIMIT" -eq 0 ]; then return 1; fi
    if [ "$(message_count)" -le 2 ]; then return 1; fi
    [ "$(context_used)" -gt "$SSA_LIMIT" ]
}

message_count() {
    # shellcheck disable=SC2086
    jq $JQ_BINARY_FLAG -r '.messages | length' "$LOG_FILE" ||
        die "cannot read context"
}

over_prompt_limit() {
    [ "$SSA_PROMPTS" -gt 0 ] && [ "$PROMPT_COUNTER" -gt "$SSA_PROMPTS" ]
}

call_model() {
    begin_model_turn
    send_request
    save_model_turn
    save_log '.messages += [{role:"assistant", content:.turns[-1].reply}]'
    REPLY=$(print_reply)
}

begin_model_turn() {
    # shellcheck disable=SC2086
    save_log \
        --arg model "$REQUEST_MODEL" \
        --argjson extra "$(reasoning_extra)" \
        --argjson request "$(request_extra)" \
        "($CONTEXT_WINDOW_JQ)"' as $body | .turns += [{request:$body,
          response:"", reply:"", output:"", exit_code:null}]'
}

save_log() {
    try_save_log "$@" || die "cannot update log"
}

reasoning_extra() {
    # shellcheck disable=SC2086
    jq $JQ_BINARY_FLAG -cn \
        --arg value "$SSA_REASONING" \
        '{reasoning_effort:$value}'
}

request_extra() {
    if [ -z "$SSA_JSON" ]; then
        printf '%s\n' '{}'
    else
        printf '%s\n' "$SSA_JSON"
    fi
}

send_request() {
    verbose "curl $SSA_URL"
    if [ -n "$SSA_KEY" ]; then
        CURL_RESPONSE=$(post_curl -H "Authorization: Bearer $SSA_KEY") ||
            die "curl failed"
    else
        CURL_RESPONSE=$(post_curl) || die "curl failed"
    fi
}

post_curl() {
    # shellcheck disable=SC2086
    jq $JQ_BINARY_FLAG -cj '.turns[-1].request' "$LOG_FILE" |
        curl -sS --fail \
            --retry 4 --retry-connrefused --retry-max-time 120 \
            --connect-timeout 30 \
            -H "Content-Type: application/json" \
            "$@" \
            --data-binary @- \
            "$SSA_URL"
}

save_model_turn() {
    # shellcheck disable=SC2086
    if printf '%s' "$CURL_RESPONSE" | jq $JQ_BINARY_FLAG -e \
        '.choices[0].message.content | type == "string"' >/dev/null 2>&1
    then
        UPDATED_LOG=$(printf '%s' "$CURL_RESPONSE" |
            jq $JQ_BINARY_FLAG -Rs --slurpfile log "$LOG_FILE" \
                '. as $raw | ($raw | fromjson) as $parsed | $log[0]
                 | .turns[-1].response = $raw
                 | .turns[-1].reply =
                     $parsed.choices[0].message.content') ||
            die "cannot update log"
        commit_log || die "cannot update log"
        return
    fi
    UPDATED_LOG=$(printf '%s' "$CURL_RESPONSE" |
        jq $JQ_BINARY_FLAG -Rs --slurpfile log "$LOG_FILE" \
            '. as $raw | $log[0]
             | .turns[-1].response = $raw
             | .turns[-1].reply = ""') || UPDATED_LOG=""
    if [ -n "$UPDATED_LOG" ]; then commit_log || :; fi
    die "invalid chat response"
}

print_reply() {
    # shellcheck disable=SC2086
    jq $JQ_BINARY_FLAG -rj '.turns[-1].reply' "$LOG_FILE"
}

dispatch_reply() {
    if ! reply_is_script; then
        verbose "reply: invalid script"
        tell_invalid_script
    else
        verbose "reply: script"
        apply_script_menu
    fi
}

reply_is_script() {
    if reply_is_blank; then return 1; fi
    printf '%s\n' "$REPLY" | sh -n >/dev/null 2>&1
}

reply_is_blank() {
    if printf '%s\n' "$REPLY" | grep -q '[^[:space:]]'; then return 1; fi
    return 0
}

tell_invalid_script() {
    printf '%s\n\n%s\n' \
        "model generated an invalid script, trying again" "$REPLY"
    ACTION_OUTPUT="invalid script
"
    ACTION_EXIT=1
    save_turn_output
    append_user_with_status "invalid script
"
}

apply_script_menu() {
    if ask_to_apply; then
        run_script
    elif [ "$MENU" = restart ]; then
        restart_loop
    fi
}

ask_to_apply() {
    show_reply
    if [ "$SSA_YES" = 1 ]; then
        MENU=yes
    else
        ask_menu
    fi
    if [ "$MENU" = yes ]; then return 0; else return 1; fi
}

show_reply() {
    if [ "$SSA_YES" = 1 ]; then
        printf '%s\n' "$REPLY"
    else
        printf '%s\n' "$REPLY" | sanitize_output >/dev/tty ||
            die "need /dev/tty or set SSA_YES=1"
    fi
}

sanitize_output() {
    sed -e "s/$(printf '\r')/\\\\r/g" |
        sed -e "s/$(printf '\033')/\\\\e/g" |
        sed -e "s/[^[:print:]$(printf '\t')]/?/g"
}

ask_menu() {
    while :; do
        printf 'Run this script? [Y]es [N]o [Q]uit [R]estart ' \
            >/dev/tty ||
            die "need /dev/tty or set SSA_YES=1"
        IFS= read -r ANSWER </dev/tty || die "need /dev/tty or set SSA_YES=1"
        case $ANSWER in
            y|Y) MENU=yes; return ;;
            n|N) MENU=no; read_feedback; return ;;
            q|Q) MENU=quit; LOOP_STATUS=quit; return ;;
            r|R) MENU=restart; return ;;
            *)  printf '%s\n' 'answer only Y N Q or R' >/dev/tty ||
                    die "need /dev/tty or set SSA_YES=1"
                ;;
        esac
    done
}

read_feedback() {
    printf 'feedback: ' >/dev/tty || die "need /dev/tty or set SSA_YES=1"
    IFS= read -r ANSWER </dev/tty || die "need /dev/tty or set SSA_YES=1"
    if [ -z "$ANSWER" ]; then ANSWER="The user sent no text."; fi
    append_user_with_status "User did not allow script to run. Reason:
$ANSWER
"
}

run_script() {
    FINISH_REQUESTED=0
    RESTART_REQUESTED=0
    ACTION_OUTPUT=$(
        unset SSA_KEY
        sh -c "$EDIT_FUNCTION
$ASK_FUNCTION
$FINISH_FUNCTION
$RESTART_FUNCTION
$REPLY" </dev/null 2>&1
        status=$?
        # A final dot keeps the script's trailing newlines.
        printf .
        exit $status
    )
    store_action_result $?
    finish_action
    if [ "$ACTION_EXIT" -eq 0 ] && [ "$FINISH_REQUESTED" = 1 ]; then
        LOOP_STATUS=done
    elif [ "$RESTART_REQUESTED" = 1 ]; then
        restart_loop
    fi
}

store_action_result() {
    ACTION_EXIT=$1
    ACTION_OUTPUT=${ACTION_OUTPUT%.}
    if output_is_text; then return; fi
    ACTION_OUTPUT=$(printf '%s' "$ACTION_OUTPUT" | od -An -tx1) ||
        die "cannot format binary output"
}

output_is_text() {
    if printf '%s' "$ACTION_OUTPUT" |
        jq $JQ_BINARY_FLAG -Rs . >/dev/null 2>&1
    then
        return 0
    fi
    return 1
}

finish_action() {
    show_action_output
    printf 'Exit code: %s\n' "$ACTION_EXIT"
    save_turn_output
    append_action_result
}

show_action_output() {
    if [ -n "$ACTION_OUTPUT" ]; then printf '%s' "$ACTION_OUTPUT"; fi
}

save_turn_output() {
    # shellcheck disable=SC2086
    UPDATED_LOG=$(printf '%s' "$ACTION_OUTPUT" |
        jq $JQ_BINARY_FLAG -Rs \
            --argjson code "$ACTION_EXIT" \
            --slurpfile log "$LOG_FILE" \
            '. as $raw | $log[0] | .turns[-1].output = $raw
             | .turns[-1].exit_code = $code') || die "cannot update log"
    commit_log || die "cannot update log"
}

append_action_result() {
    BODY=$(printf 'Output:\n\n%s\n\nExit code: %s\n.' \
        "$ACTION_OUTPUT" "$ACTION_EXIT")
    append_user_with_status "${BODY%.}"
}

append_user_with_status() {
    USED=$(pending_context "$1")
    print_run_status "$USED"
    {
        printf '%s' "$1"
        print_run_status "$USED"
    } | append_user_text
}

pending_context() {
    printf '%s\n' "$(( $(context_used) + $(text_length "$1") ))"
}

context_used() {
    # shellcheck disable=SC2086
    jq $JQ_BINARY_FLAG -r \
        '[.messages[].content | length] | add // 0' \
        "$LOG_FILE" || die "cannot read context"
}

text_length() {
    # shellcheck disable=SC2086
    printf '%s' "$1" | jq $JQ_BINARY_FLAG -Rs 'length' ||
        die "cannot read context"
}

print_run_status() {
    if [ "$SSA_LIMIT" -eq 0 ]; then
        printf 'Context: %s (no context cap)\n' "$1"
    else
        printf 'Context: %s / %s\n' "$1" "$SSA_LIMIT"
    fi
    if [ "$SSA_PROMPTS" -eq 0 ]; then
        printf 'Prompts: %s (no prompt limit)\n' "$PROMPT_COUNTER"
    else
        printf 'Prompts: %s / %s\n' "$PROMPT_COUNTER" "$SSA_PROMPTS"
    fi
}

append_user_text() {
    # shellcheck disable=SC2086
    UPDATED_LOG=$(jq $JQ_BINARY_FLAG -Rs --slurpfile log "$LOG_FILE" \
        '. as $text | $log[0] | .messages += [{role:"user", content:$text}]') ||
        die "cannot update log"
    commit_log || die "cannot update log"
}

restart_loop() {
    verbose "restart"
    printf '%s\n' "restarting"
    set_log_status restart
    RESTARTING=1
    RESTART_REQUESTED=0
    setup_log
    log_settings
    verbose "log file: $LOG_FILE"
    setup_messages
}

finish_run() {
    case $LOOP_STATUS in
        done)
            set_log_status done
            exit 0
            ;;
        quit)
            set_log_status quit
            exit 0
            ;;
        hit\ max)
            set_log_status "hit max"
            printf 'hit max: stopped after SSA_PROMPTS (%s)\n' \
                "$SSA_PROMPTS" >&2
            exit 1
            ;;
        *) die "unknown loop status $LOOP_STATUS" ;;
    esac
}

die() {
    printf '%s\n' "$*" >&2
    stop_server
    set_log_status "die: $*"
    if [ "$SSA_VERBOSE" = 1 ] && [ -n "${LOG_FILE:-}" ] && [ -f "$LOG_FILE" ]
    then
        printf 'log file: %s\n' "$LOG_FILE" >&2
    fi
    exit 1
}

stop_server() {
    if [ -z "$SERVER_PID" ] && [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ]; then
        read_server_pid
    fi
    if [ -n "$SERVER_PID" ]; then
        verbose "stop server"
        kill "$SERVER_PID" 2>/dev/null || :
        SERVER_PID=""
    elif [ -n "$READER_PID" ]; then
        kill "$READER_PID" 2>/dev/null || :
    fi
    if [ -z "$READER_PID" ]; then return; fi
    wait "$READER_PID" 2>/dev/null || :
    READER_PID=""
}

read_server_pid() {
    # shellcheck disable=SC2086
    SERVER_PID=$(jq $JQ_BINARY_FLAG -r '.server_pid // empty' "$LOG_FILE") ||
        SERVER_PID=""
}

verbose() {
    if [ "$SSA_VERBOSE" = 1 ]; then printf 'restartssa: %s\n' "$*" >&2; fi
}

set_log_status() {
    if [ -z "${LOG_FILE:-}" ] || [ ! -f "$LOG_FILE" ]; then return 0; fi
    try_save_log --arg status "$1" '.status = $status' || return 0
}

try_save_log() {
    # shellcheck disable=SC2086
    UPDATED_LOG=$(jq $JQ_BINARY_FLAG "$@" "$LOG_FILE") || return 1
    commit_log
}

commit_log() {
    printf '%s\n' "$UPDATED_LOG" >"$LOG_FILE" || return 1
}
main "$@"
