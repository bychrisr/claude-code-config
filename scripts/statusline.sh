#!/bin/bash
# Three-line statusline with context bar + account usage limits
#
# Line 1: Model, folder, branch
# Line 2: Context bar, context %, tokens used/total, cost, duration, cache%
# Line 3: Session limit (5h) | Weekly all models | Weekly Sonnet
#
# Usage limits fetched from api.anthropic.com/api/oauth/usage
# Cached in ~/.claude/usage-cache.json for 2 minutes to avoid API spam

# Read stdin (Claude Code passes JSON data via stdin)
stdin_data=$(cat)

# Single jq call - extract all session values at once
IFS=$'\t' read -r current_dir model_name cost duration_ms ctx_used ctx_tokens ctx_window cache_pct < <(
    echo "$stdin_data" | jq -r '[
        .workspace.current_dir // "unknown",
        .model.display_name // "Unknown",
        (try (.cost.total_cost_usd // 0 | . * 100 | floor / 100) catch 0),
        (.cost.total_duration_ms // 0),
        (try (
            if (.context_window.remaining_percentage // null) != null then
                100 - (.context_window.remaining_percentage | floor)
            elif (.context_window.context_window_size // 0) > 0 then
                (((.context_window.current_usage.input_tokens // 0) +
                  (.context_window.current_usage.cache_creation_input_tokens // 0) +
                  (.context_window.current_usage.cache_read_input_tokens // 0)) * 100 /
                 .context_window.context_window_size) | floor
            else "null" end
        ) catch "null"),
        (try (
            (.context_window.current_usage.input_tokens // 0) +
            (.context_window.current_usage.cache_creation_input_tokens // 0) +
            (.context_window.current_usage.cache_read_input_tokens // 0)
        ) catch 0),
        (.context_window.context_window_size // 0),
        (try (
            (.context_window.current_usage // {}) |
            if (.input_tokens // 0) + (.cache_read_input_tokens // 0) > 0 then
                ((.cache_read_input_tokens // 0) * 100 /
                 ((.input_tokens // 0) + (.cache_read_input_tokens // 0))) | floor
            else 0 end
        ) catch 0)
    ] | @tsv'
)

# Fallback: if jq crashed entirely
if [ -z "$current_dir" ] && [ -z "$model_name" ]; then
    current_dir=$(echo "$stdin_data" | jq -r '.workspace.current_dir // .cwd // "unknown"' 2>/dev/null)
    model_name=$(echo "$stdin_data" | jq -r '.model.display_name // "Unknown"' 2>/dev/null)
    cost=$(echo "$stdin_data" | jq -r '(.cost.total_cost_usd // 0)' 2>/dev/null)
    duration_ms=$(echo "$stdin_data" | jq -r '(.cost.total_duration_ms // 0)' 2>/dev/null)
    ctx_used=""; ctx_tokens=0; ctx_window=0; cache_pct=0
    : "${current_dir:=unknown}" "${model_name:=Unknown}" "${cost:=0}" "${duration_ms:=0}"
fi

# ── Account usage limits (cached 2 minutes) ──────────────────────────────────
USAGE_CACHE="$HOME/.claude/usage-cache.json"
CACHE_TTL=120

fetch_usage() {
    local now
    now=$(date +%s)

    # Use cache if fresh
    if [[ -f "$USAGE_CACHE" ]]; then
        local cache_time
        cache_time=$(jq -r '.cached_at // 0' "$USAGE_CACHE" 2>/dev/null)
        if [[ $((now - cache_time)) -lt $CACHE_TTL ]]; then
            cat "$USAGE_CACHE"
            return
        fi
    fi

    # Fetch fresh
    local token
    token=$(jq -r '.claudeAiOauth.accessToken // empty' "$HOME/.claude/.credentials.json" 2>/dev/null)
    [[ -z "$token" ]] && { [[ -f "$USAGE_CACHE" ]] && cat "$USAGE_CACHE" || echo "{}"; return; }

    local response
    response=$(curl -sf --max-time 4 \
        -H "Authorization: Bearer $token" \
        -H "Content-Type: application/json" \
        -H "anthropic-version: 2023-06-01" \
        -H "anthropic-beta: oauth-2025-04-20" \
        "https://api.anthropic.com/api/oauth/usage" 2>/dev/null)

    if [[ -n "$response" ]] && echo "$response" | jq -e '.five_hour' &>/dev/null; then
        echo "$response" | jq ". + {cached_at: $now}" > "$USAGE_CACHE" 2>/dev/null
        echo "$response"
    else
        [[ -f "$USAGE_CACHE" ]] && cat "$USAGE_CACHE" || echo "{}"
    fi
}

# Parse reset timestamp → human-readable countdown or day
format_reset() {
    local iso="$1"
    [[ -z "$iso" || "$iso" == "null" ]] && echo "?" && return

    local reset_epoch
    reset_epoch=$(date -d "$iso" +%s 2>/dev/null) || { echo "?"; return; }
    local now_epoch
    now_epoch=$(date +%s)
    local diff=$(( reset_epoch - now_epoch ))

    if [[ $diff -le 0 ]]; then
        echo "agora"
    elif [[ $diff -lt 3600 ]]; then
        echo "${diff}m" | awk '{printf "%dm", $1/60}'
    elif [[ $diff -lt 86400 ]]; then
        local h=$(( diff / 3600 ))
        local m=$(( (diff % 3600) / 60 ))
        echo "${h}h${m}m"
    else
        LC_TIME=C date -d "$iso" +"%a %Hh" 2>/dev/null || echo "?"
    fi
}

# usage_data fetched in background to keep statusline responsive
usage_data=$(fetch_usage 2>/dev/null)

IFS=$'\t' read -r sess_pct sess_reset_at week_pct week_reset_at sonnet_pct sonnet_reset_at < <(
    echo "$usage_data" | jq -r '[
        (.five_hour.utilization // "null" | if . == "null" then "null" else floor | tostring end),
        (.five_hour.resets_at // "null"),
        (.seven_day.utilization // "null" | if . == "null" then "null" else floor | tostring end),
        (.seven_day.resets_at // "null"),
        (.seven_day_sonnet.utilization // "null" | if . == "null" then "null" else floor | tostring end),
        (.seven_day_sonnet.resets_at // "null")
    ] | @tsv' 2>/dev/null
)

# ── Git info ──────────────────────────────────────────────────────────────────
if cd "$current_dir" 2>/dev/null; then
    git_branch=$(git -c core.useBuiltinFSMonitor=false branch --show-current 2>/dev/null)
    git_root=$(git -c core.useBuiltinFSMonitor=false rev-parse --show-toplevel 2>/dev/null)
fi

if [ -n "$git_root" ]; then
    repo_name=$(basename "$git_root")
    folder_name=$([ "$current_dir" = "$git_root" ] && echo "$repo_name" || basename "$current_dir")
else
    folder_name=$(basename "$current_dir")
fi

# ── Context progress bar ──────────────────────────────────────────────────────
progress_bar=""
bar_width=12
ctx_pct=""
ctx_token_display=""

if [ -n "$ctx_used" ] && [ "$ctx_used" != "null" ]; then
    filled=$((ctx_used * bar_width / 100))
    empty=$((bar_width - filled))

    if [ "$ctx_used" -lt 50 ]; then
        bar_color='\033[32m'
    elif [ "$ctx_used" -lt 80 ]; then
        bar_color='\033[33m'
    else
        bar_color='\033[31m'
    fi

    progress_bar="${bar_color}"
    for ((i=0; i<filled; i++)); do progress_bar="${progress_bar}█"; done
    progress_bar="${progress_bar}\033[2m"
    for ((i=0; i<empty; i++)); do progress_bar="${progress_bar}⣿"; done
    progress_bar="${progress_bar}\033[0m"
    ctx_pct="${ctx_used}%"

    # Token count display (e.g. 45k/200k)
    if [ "$ctx_window" -gt 0 ] 2>/dev/null; then
        tok_used_k=$(( ctx_tokens / 1000 ))
        tok_total_k=$(( ctx_window / 1000 ))
        ctx_token_display="${tok_used_k}k/${tok_total_k}k"
    fi
fi

# ── Session duration ──────────────────────────────────────────────────────────
session_time=""
if [ "$duration_ms" -gt 0 ] 2>/dev/null; then
    total_sec=$((duration_ms / 1000))
    hours=$((total_sec / 3600))
    minutes=$(((total_sec % 3600) / 60))
    seconds=$((total_sec % 60))
    if [ "$hours" -gt 0 ]; then
        session_time="${hours}h ${minutes}m"
    elif [ "$minutes" -gt 0 ]; then
        session_time="${minutes}m ${seconds}s"
    else
        session_time="${seconds}s"
    fi
fi

# ── Build output ──────────────────────────────────────────────────────────────
SEP='\033[2m│\033[0m'
short_model=$(echo "$model_name" | sed -E 's/Claude [0-9.]+ //; s/^Claude //')

# LINE 1: [Model] 📁 folder │ 🌿 branch
line1=$(printf '\033[37m[%s]\033[0m' "$short_model")
line1="$line1 $(printf '\033[94m📁 %s\033[0m' "$folder_name")"
if [ -n "$git_branch" ]; then
    line1="$line1 $(printf '%b \033[96m🌿 %s\033[0m' "$SEP" "$git_branch")"
fi

# LINE 2: bar ctx% (tokens) │ $cost │ ⏱ time │ ↻cache%
line2=""
[ -n "$progress_bar" ] && line2=$(printf '%b' "$progress_bar")
if [ -n "$ctx_pct" ]; then
    if [ -n "$ctx_token_display" ]; then
        line2="$line2 $(printf '\033[37m%s \033[2m(%s)\033[0m' "$ctx_pct" "$ctx_token_display")"
    else
        line2="$line2 $(printf '\033[37m%s\033[0m' "$ctx_pct")"
    fi
fi
if [ -n "$line2" ]; then
    line2="$line2 $(printf '%b \033[33m$%s\033[0m' "$SEP" "$cost")"
else
    line2=$(printf '\033[33m$%s\033[0m' "$cost")
fi
[ -n "$session_time" ] && line2="$line2 $(printf '%b \033[36m⏱ %s\033[0m' "$SEP" "$session_time")"
[ "$cache_pct" -gt 0 ] 2>/dev/null && line2="$line2 $(printf ' \033[2m↻%s%%\033[0m' "$cache_pct")"

# LINE 3: account limits
line3=""
if [ -n "$sess_pct" ] && [ "$sess_pct" != "null" ]; then
    # Color based on threshold (green <50%, yellow 50-79%, red 80%+)
    if [ "$sess_pct" -lt 50 ] 2>/dev/null; then sess_color='\033[32m'
    elif [ "$sess_pct" -lt 80 ] 2>/dev/null; then sess_color='\033[33m'
    else sess_color='\033[31m'; fi

    sess_reset=$(format_reset "$sess_reset_at")
    line3="$(printf '\033[2mSession:\033[0m %b%s%%\033[0m \033[2m⟳%s\033[0m' "$sess_color" "$sess_pct" "$sess_reset")"

    if [ -n "$week_pct" ] && [ "$week_pct" != "null" ]; then
        if [ "$week_pct" -lt 50 ] 2>/dev/null; then week_color='\033[32m'
        elif [ "$week_pct" -lt 80 ] 2>/dev/null; then week_color='\033[33m'
        else week_color='\033[31m'; fi

        week_reset=$(format_reset "$week_reset_at")
        line3="$line3 $(printf '%b \033[2m7d all:\033[0m %b%s%%\033[0m \033[2m⟳%s\033[0m' "$SEP" "$week_color" "$week_pct" "$week_reset")"
    fi

    if [ -n "$sonnet_pct" ] && [ "$sonnet_pct" != "null" ]; then
        if [ "$sonnet_pct" -lt 50 ] 2>/dev/null; then son_color='\033[32m'
        elif [ "$sonnet_pct" -lt 80 ] 2>/dev/null; then son_color='\033[33m'
        else son_color='\033[31m'; fi

        line3="$line3 $(printf '%b \033[2mSonnet:\033[0m %b%s%%\033[0m \033[2m⟳%s\033[0m' "$SEP" "$son_color" "$sonnet_pct" "$(format_reset "$sonnet_reset_at")")"
    fi
fi

# Output
if [ -n "$line3" ]; then
    printf '%b\n\n%b\n\n%b' "$line1" "$line2" "$line3"
else
    printf '%b\n\n%b' "$line1" "$line2"
fi
