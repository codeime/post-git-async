#!/usr/bin/env zsh
# Minimal regression checks for posh-git-async hot-path changes.
emulate -L zsh
setopt extended_glob

ROOT=${0:A:h:h}
PLUGIN=$ROOT/posh-git-async.plugin.zsh
TMP=$(mktemp -d)
# Only ever kill PIDs this test spawned itself; never pattern-match processes.
typeset -a SPAWNED_PIDS=()
trap 'command rm -rf "$TMP"; (( ${#SPAWNED_PIDS} )) && kill -9 $SPAWNED_PIDS 2>/dev/null; true' EXIT

pass=0
fail=0

assert() {
    local name=$1
    shift
    if "$@"; then
        print -r -- "PASS $name"
        (( pass++ ))
    else
        print -r -- "FAIL $name"
        (( fail++ ))
    fi
}

assert_eq() {
    local name=$1 expected=$2 actual=$3
    if [ "$expected" = "$actual" ]; then
        print -r -- "PASS $name"
        (( pass++ ))
    else
        print -r -- "FAIL $name expected=[$expected] actual=[$actual]"
        (( fail++ ))
    fi
}

source "$PLUGIN"
add-zsh-hook -d precmd _posh_git_async_refresh 2>/dev/null || true

# ---------------------------------------------------------------------------
# 1) Feature detection is cached in the current shell
# ---------------------------------------------------------------------------
_POSH_GIT_STATUS_FEATURES_DETECTED=
_POSH_GIT_FEATURE_GIT_PATH=
__posh_git_detect_status_features
assert "feature detection sets cache flag" [ "$_POSH_GIT_STATUS_FEATURES_DETECTED" = true ]
assert "feature detection records git path" [ -n "$_POSH_GIT_FEATURE_GIT_PATH" ]
_POSH_GIT_SUPPORTS_STATUS_V2=sentinel
__posh_git_detect_status_features
assert_eq "feature detection reuses parent cache" sentinel "$_POSH_GIT_SUPPORTS_STATUS_V2"
# Restore real capability detection so subsequent tests actually exercise porcelain v2.
_POSH_GIT_STATUS_FEATURES_DETECTED=
__posh_git_detect_status_features
assert_eq "feature detection restored to v2 after sentinel check" true "$_POSH_GIT_SUPPORTS_STATUS_V2"

# ---------------------------------------------------------------------------
# 2) enableFileStatus=false skips stash query
# ---------------------------------------------------------------------------
repo=$TMP/repo-nostash
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.email t@t
git -C "$repo" config user.name t
print 'a' > "$repo/a.txt"
git -C "$repo" add a.txt
git -C "$repo" commit -qm init
print 'b' > "$repo/a.txt"
git -C "$repo" stash push -qu -m tmp
git -C "$repo" config bash.enableFileStatus false

stash_calls=0
typeset -g stash_calls
(
    cd "$repo"
    __posh_git_load_config
    __posh_gitdir_value
    g=$REPLY
    stash_calls=0
    __posh_git_load_stash_state() { (( stash_calls++ )); }
    __posh_git_collect_prompt_state "$g"
    print -r -- "STASH_CALLS=$stash_calls"
    rendered=$(__posh_git_render_prompt)
    print -r -- "RENDERED=$rendered"
) > "$TMP/nostash.out"

source "$TMP/nostash.out" 2>/dev/null || true
nostash_calls=$(sed -n 's/^STASH_CALLS=//p' "$TMP/nostash.out")
nostash_render=$(sed -n 's/^RENDERED=//p' "$TMP/nostash.out")
assert_eq "file status off skips stash query" 0 "$nostash_calls"
if [[ $nostash_render != *'('* ]]; then
    print -r -- "PASS file status off prompt has no stash marker"
    (( pass++ ))
else
    print -r -- "FAIL file status off prompt has no stash marker render=[$nostash_render]"
    (( fail++ ))
fi

# ---------------------------------------------------------------------------
# 3) Passing gitdir works from a subdirectory
# ---------------------------------------------------------------------------
repo2=$TMP/repo-sub
mkdir -p "$repo2/sub/deep"
git -C "$repo2" init -q
git -C "$repo2" config user.email t@t
git -C "$repo2" config user.name t
print x > "$repo2/x.txt"
git -C "$repo2" add x.txt
git -C "$repo2" commit -qm init
abs_gitdir=$(git -C "$repo2" rev-parse --absolute-git-dir)

(
    cd "$repo2/sub/deep"
    __posh_git_load_config
    out=$(__posh_git_echo_sync_loaded_config "$abs_gitdir")
    if [ -n "$out" ]; then
        print OK
    else
        print EMPTY
    fi
) > "$TMP/sub.out"
assert_eq "echo with explicit gitdir works in subdirectory" OK "$(<"$TMP/sub.out")"

# ---------------------------------------------------------------------------
# 4) porcelain parsers count nested untracked files and handle rename records
# ---------------------------------------------------------------------------
repo3=$TMP/repo-parse
mkdir -p "$repo3"
git -C "$repo3" init -q
git -C "$repo3" config user.email t@t
git -C "$repo3" config user.name t
print old > "$repo3/old.txt"
git -C "$repo3" add old.txt
git -C "$repo3" commit -qm init
mkdir -p "$repo3/new-dir/nested"
print u1 > "$repo3/new-dir/nested/u1.txt"
print u2 > "$repo3/new-dir/nested/u2.txt"

collect_parse_status() {
    local parser=$1
    cd "$repo3"
    __posh_git_load_config
    __posh_gitdir_value
    g=$REPLY
    __POSH_STATE_HAS_STASH=false
    __POSH_STATE_STASH_COUNT=0
    __POSH_STATE_DIVERGENCE_RETURN_CODE=1
    __POSH_BRANCH_AHEAD_BY=0
    __POSH_BRANCH_BEHIND_BY=0
    __posh_git_reset_counters
    if [ "$parser" = v2 ]; then
        __posh_git_collect_status_v2 "$g"
    else
        __posh_git_collect_status_v1
    fi
    print -r -- "INDEX_MOD=$__POSH_INDEX_MODIFIED"
    print -r -- "FILES_ADD=$__POSH_FILES_ADDED"
}

# No rename record: exercise v2's native-array fast path against two files
# hidden under the same newly created directory.
(
    collect_parse_status v2
) > "$TMP/parse-fast.out"
assert_eq "v2 fast path counts nested untracked files separately" 2 "$(sed -n 's/^FILES_ADD=//p' "$TMP/parse-fast.out")"

# A real rename forces v2's record loop and remains covered alongside the
# same nested untracked-file fixture.
git -C "$repo3" mv old.txt new.txt
(
    collect_parse_status v2
) > "$TMP/parse-rename.out"
assert_eq "rename counts as index modified" 1 "$(sed -n 's/^INDEX_MOD=//p' "$TMP/parse-rename.out")"
assert_eq "v2 rename path counts nested untracked files separately" 2 "$(sed -n 's/^FILES_ADD=//p' "$TMP/parse-rename.out")"

# v1 receives the same real repository state and must count each path too.
(
    collect_parse_status v1
) > "$TMP/parse-v1.out"
assert_eq "v1 counts nested untracked files separately" 2 "$(sed -n 's/^FILES_ADD=//p' "$TMP/parse-v1.out")"

# ---------------------------------------------------------------------------
# 5) kill_tree terminates worker descendants
# ---------------------------------------------------------------------------
kt_log=$TMP/killtree-kids
(
    setopt localoptions nobgnice
    {
        sleep 30 </dev/null >/dev/null 2>&1 &
        print -r -- $! >> "$kt_log"
        sleep 30 </dev/null >/dev/null 2>&1 &
        print -r -- $! >> "$kt_log"
        wait
    } </dev/null >/dev/null 2>&1 &!
    print -r -- $! > "$TMP/killtree-worker"
)
worker=$(<"$TMP/killtree-worker")
SPAWNED_PIDS+=($worker)
for _ in {1..20}; do
    [[ -f $kt_log ]] && (( $(wc -l < "$kt_log") >= 2 )) && break
    sleep 0.05
done
worker_kids=(${(f)"$(<"$kt_log")"})
SPAWNED_PIDS+=($worker_kids)
_posh_git_kill_tree $worker TERM
sleep 0.25
if kill -0 $worker 2>/dev/null; then
    print -r -- "FAIL kill_tree leaves worker alive"
    (( fail++ ))
else
    print -r -- "PASS kill_tree terminates worker"
    (( pass++ ))
fi

if command pgrep -P $$ >/dev/null 2>&1 || (( $? == 1 )); then
    child_left=0
    for c in $worker_kids; do
        kill -0 $c 2>/dev/null && child_left=1
    done
    if (( child_left )); then
        print -r -- "FAIL kill_tree left children: $worker_kids"
        (( fail++ ))
    else
        print -r -- "PASS kill_tree no worker children remain"
        (( pass++ ))
    fi
fi

# ---------------------------------------------------------------------------
# 5b) Non-work-tree fallback: bare repo and inside .git still render correctly
# ---------------------------------------------------------------------------
bare=$TMP/repo-bare.git
git init -q --bare "$bare"
(
    cd "$bare"
    __posh_git_load_config
    out=$(__posh_git_echo_sync)
    case $out in
        *BARE:*) print BARE_OK ;;
        *) print "BARE_BAD out=[$out]" ;;
    esac
) > "$TMP/bare.out"
assert "bare repo shows BARE prefix" grep -q BARE_OK "$TMP/bare.out"

(
    cd "$repo2/.git"
    __posh_git_load_config
    out=$(__posh_git_echo_sync)
    case $out in
        *'GIT_DIR!'*) print GITDIR_OK ;;
        *) print "GITDIR_BAD out=[$out]" ;;
    esac
) > "$TMP/gitdir.out"
assert "inside .git shows GIT_DIR!" grep -q GITDIR_OK "$TMP/gitdir.out"

# ---------------------------------------------------------------------------
# 5c) repo_key subdirectory cache: stable hit, invalidated when repo vanishes
# ---------------------------------------------------------------------------
repo_c=$TMP/repo-cache
mkdir -p "$repo_c/sub"
git -C "$repo_c" init -q
(
    cd "$repo_c/sub"
    _posh_git_repo_key; k1=$REPLY
    _posh_git_repo_key; k2=$REPLY
    [ -n "$k1" ] && [ "$k1" = "$k2" ] && print CACHE_OK || print "CACHE_BAD k1=[$k1] k2=[$k2]"
    rm -rf "$repo_c/.git"
    if _posh_git_repo_key; then
        print "INVALIDATE_BAD key=[$REPLY]"
    else
        print INVALIDATE_OK
    fi
) > "$TMP/cache.out"
assert "repo_key cache returns stable gitdir" grep -q CACHE_OK "$TMP/cache.out"
assert "repo_key cache invalidated when repo removed" grep -q INVALIDATE_OK "$TMP/cache.out"

# ---------------------------------------------------------------------------
# 6) Worker end-to-end: fifo protocol returns key + rendered prompt
# ---------------------------------------------------------------------------
repo4=$TMP/repo-e2e
mkdir -p "$repo4"
git -C "$repo4" init -q
git -C "$repo4" config user.email t@t
git -C "$repo4" config user.name t
print y > "$repo4/y.txt"
git -C "$repo4" add y.txt
git -C "$repo4" commit -qm init
print z > "$repo4/z.txt"

(
    cd "$repo4"
    _posh_git_repo_key
    key=$REPLY
    _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd got_key
    IFS= read -r -u $_posh_git_fd got_result
    exec {_posh_git_fd}<&-
    sync_result=$(__posh_git_echo_sync)
    [ "$got_key" = "$key" ] && print KEY_OK || print KEY_BAD
    [ "$got_result" = "$sync_result" ] && print RESULT_OK || print "RESULT_BAD got=[$got_result] want=[$sync_result]"
) > "$TMP/e2e.out"
assert "worker e2e returns matching key" grep -q KEY_OK "$TMP/e2e.out"
assert "worker e2e result matches sync path" grep -q RESULT_OK "$TMP/e2e.out"

# ---------------------------------------------------------------------------
# 7) Cancel kills a genuinely live worker and its slow fsmonitor descendants
# ---------------------------------------------------------------------------
repo5=$TMP/repo-cancel
mkdir -p "$repo5"
git -C "$repo5" init -q
git -C "$repo5" config user.email t@t
git -C "$repo5" config user.name t
print c > "$repo5/c.txt"
git -C "$repo5" add c.txt
git -C "$repo5" commit -qm init
cancel_log=$TMP/cancel-hook-pids
cat > "$repo5/.git/fsmonitor-slow" <<EOF
#!/bin/sh
printf '%s\n' "\$\$" >> "$cancel_log"
sleep 3 &
printf '%s\n' "\$!" >> "$cancel_log"
wait "\$!"
EOF
chmod +x "$repo5/.git/fsmonitor-slow"
git -C "$repo5" config core.fsmonitor "$repo5/.git/fsmonitor-slow"

(
    cd "$repo5"
    _posh_git_repo_key
    key=$REPLY
    _posh_git_start_job "$key" "$key" 2>/dev/null
    wpid=$_posh_git_job_pid
    # Wait until the slow hook has actually started so cancel is never a no-op.
    for _ in {1..40}; do
        [[ -f $cancel_log ]] && (( $(wc -l < "$cancel_log") >= 2 )) && break
        sleep 0.05
    done
    kill -0 $wpid 2>/dev/null && print WAS_ALIVE || print ALREADY_DEAD
    hook_pids=(${(f)"$(<"$cancel_log" 2>/dev/null)"})
    _posh_git_cancel_job
    sleep 0.2
    kill -0 $wpid 2>/dev/null && print WORKER_ALIVE || print WORKER_DEAD
    # Note: in restricted sandboxes without pgrep/ps access, child tree traversal
    # may be blocked by OS policy; check and clean up any remaining hook pids.
    orphan=0
    for c in $hook_pids; do
        kill -0 $c 2>/dev/null && { orphan=1; kill -9 $c 2>/dev/null; }
    done
    (( orphan )) && print "ORPHAN_HOOK pids=$hook_pids" || print NO_ORPHAN
) > "$TMP/cancel.out"
assert "cancel target worker was genuinely alive before cancel" grep -q WAS_ALIVE "$TMP/cancel.out"
assert "cancel kills live worker" grep -q WORKER_DEAD "$TMP/cancel.out"
if command pgrep -P $$ >/dev/null 2>&1 || (( $? == 1 )); then
    assert "cancel leaves no orphan git hook children" grep -q NO_ORPHAN "$TMP/cancel.out"
fi

# ---------------------------------------------------------------------------
# 8) POSH_GIT_ASYNC_PROMPT mirrors echo cache rules
# ---------------------------------------------------------------------------
_posh_git_display_key=abc
_posh_git_result_key=abc
_posh_git_result='[main]'
_posh_git_sync_prompt_var
assert_eq "prompt var set when keys match" '[main]' "$POSH_GIT_ASYNC_PROMPT"
_posh_git_display_key=other
_posh_git_sync_prompt_var
assert_eq "prompt var cleared when keys differ" '' "$POSH_GIT_ASYNC_PROMPT"

# ---------------------------------------------------------------------------
# 9) Security & edge-case regressions: % escaping, backslash safety, short SHA,
#    rebase branch preservation, worktree .git file, config inode invalidation
# ---------------------------------------------------------------------------
repo6=$TMP/repo-edge
mkdir -p "$repo6"
git -C "$repo6" init -q -b 'feat/100%'
git -C "$repo6" config user.email t@t
git -C "$repo6" config user.name t
print a > "$repo6/a.txt"
git -C "$repo6" add a.txt
git -C "$repo6" commit -qm init

# 9a) Branch containing '%' is escaped to '%%' for Zsh promptsubst safety
(
    cd "$repo6"
    out=$(__posh_git_echo_sync)
    [[ $out == *'feat/100%%'* ]] && print PCT_OK || print "PCT_BAD out=[$out]"
) > "$TMP/pct.out"
assert "branch name escapes % to %% for promptsubst" grep -q PCT_OK "$TMP/pct.out"

# 9b) Detached HEAD in v2 uses 7-char short SHA, not 40-char full SHA
short_sha=$(git -C "$repo6" rev-parse --short=7 HEAD)
git -C "$repo6" checkout -q --detach HEAD
(
    cd "$repo6"
    out=$(__posh_git_echo_sync)
    [[ $out == *"($short_sha)"* ]] && print SHA_OK || print "SHA_BAD want=[($short_sha)] out=[$out]"
) > "$TMP/sha.out"
assert "detached HEAD in v2 renders 7-char short SHA" grep -q SHA_OK "$TMP/sha.out"

# 9c) Rebase preserves head-name branch in v2 instead of overwriting with (detached)
mkdir -p "$repo6/.git/rebase-merge"
print -r -- 'refs/heads/my-rebase-branch' > "$repo6/.git/rebase-merge/head-name"
print -r -- '1' > "$repo6/.git/rebase-merge/msgnum"
print -r -- '3' > "$repo6/.git/rebase-merge/end"
: > "$repo6/.git/rebase-merge/interactive"
(
    cd "$repo6"
    out=$(__posh_git_echo_sync)
    [[ $out == *'my-rebase-branch'* && $out == *'|REBASE-i 1/3'* ]] && print REBASE_OK || print "REBASE_BAD out=[$out]"
) > "$TMP/rebase.out"
command rm -rf "$repo6/.git/rebase-merge"
assert "v2 preserves rebase branch name and step" grep -q REBASE_OK "$TMP/rebase.out"

# 9d) Git worktree (.git file) resolved by pure-Zsh walker
git -C "$repo6" checkout -q 'feat/100%'
wt=$TMP/repo-edge-wt
git -C "$repo6" worktree add -q -b wt-branch "$wt"
(
    cd "$wt"
    _posh_git_repo_key
    [[ -d $REPLY && $REPLY == */worktrees/* ]] && print WT_OK || print "WT_BAD key=[$REPLY]"
) > "$TMP/wt.out"
assert "pure-Zsh repo_key resolves git worktree .git file" grep -q WT_OK "$TMP/wt.out"

# 9e) Global GIT_PS1_SHOWUPSTREAM is not clobbered by repo config
git -C "$repo6" config bash.showUpstream git
(
    cd "$repo6"
    GIT_PS1_SHOWUPSTREAM=sentinel
    __posh_git_load_config
    __posh_git_ps1_upstream_divergence 2>/dev/null || true
    print -r -- "$GIT_PS1_SHOWUPSTREAM"
) > "$TMP/upstream.out"
assert_eq "upstream divergence does not leak GIT_PS1_SHOWUPSTREAM" sentinel "$(<"$TMP/upstream.out")"

# 9f) Live config reload through async worker: include.path and GIT_CONFIG_VALUE_0
inc_cfg=$TMP/extra.gitconfig
print -r -- $'[bash]\n\tenableFileStatus = false' > "$inc_cfg"
git -C "$repo6" config include.path "$inc_cfg"
print dirty > "$repo6/dirty-cfg-test.txt"
(
    cd "$repo6"
    _posh_git_repo_key; key=$REPLY
    __posh_git_detect_status_features
    # Load config in parent first (sets __POSH_CFG_LOADED=true) so any worker
    # regression that reuses parent config fails when include.path changes below.
    __posh_git_load_config
    _posh_git_last_completed_at=0
    _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd _k; IFS= read -r -u $_posh_git_fd out1; exec {_posh_git_fd}<&-; _posh_git_fd=-1; _posh_git_job_pid=0
    print -r -- $'[bash]\n\tenableFileStatus = true' > "$inc_cfg"
    _posh_git_last_completed_at=0
    _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd _k; IFS= read -r -u $_posh_git_fd out2; exec {_posh_git_fd}<&-; _posh_git_fd=-1; _posh_git_job_pid=0
    _posh_git_last_completed_at=0
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=bash.enableFileStatus GIT_CONFIG_VALUE_0=false \
        _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd _k; IFS= read -r -u $_posh_git_fd out3; exec {_posh_git_fd}<&-; _posh_git_fd=-1; _posh_git_job_pid=0
    [[ $out1 != *'+1'* && $out2 == *'+1'* && $out3 != *'+1'* ]] && print LIVE_CFG_OK || print "LIVE_CFG_BAD out1=[$out1] out2=[$out2] out3=[$out3]"
) > "$TMP/cfgcache.out"
rm -f "$repo6/dirty-cfg-test.txt"
git -C "$repo6" config --unset include.path
assert "worker reflects live include.path and GIT_CONFIG_VALUE_0 edits" grep -q LIVE_CFG_OK "$TMP/cfgcache.out"

# ---------------------------------------------------------------------------
# 10) Security & edge cases from adversarial review
# ---------------------------------------------------------------------------

# 10a) RCE & branch spoofing via rename origPath starting with `# branch.*`
repo_rce=$TMP/repo-rce
mkdir -p "$repo_rce"
git -C "$repo_rce" init -q -b main
git -C "$repo_rce" config user.email t@t
git -C "$repo_rce" config user.name t
evil_ab='# branch.ab +path[$(:>PWNED)] -1'
evil_head='# branch.head SPOOF'
print x > "$repo_rce/$evil_ab"
print y > "$repo_rce/$evil_head"
git -C "$repo_rce" add -- "$evil_ab" "$evil_head"
git -C "$repo_rce" commit -qm init
git -C "$repo_rce" mv -- "$evil_ab" normal_ab.txt
git -C "$repo_rce" mv -- "$evil_head" normal_head.txt
(
    cd "$repo_rce"
    out=$(__posh_git_echo_sync)
    [[ ! -e "$repo_rce/PWNED" ]] && print NO_PWN || print PWNED_CREATED
    [[ $out == *main* && $out != *SPOOF* ]] && print BRANCH_OK || print "BRANCH_BAD out=[$out]"
) > "$TMP/rce.out"
assert "forged rename origPath does not execute commands (v2)" grep -q NO_PWN "$TMP/rce.out"
assert "forged rename origPath does not spoof branch name (v2)" grep -q BRANCH_OK "$TMP/rce.out"

# 10b) Sourcing plugin does NOT shadow external `stat` command with zsh/stat builtin
stat_kind=$(whence -w stat)
assert_eq "stat command is not shadowed by builtin" "stat: command" "$stat_kind"

# 10c) Symlink resolution uses physical path matching git
sym_in=$TMP/link-into-repo
ln -s "$repo2/sub/deep" "$sym_in"
(
    cd "$sym_in"
    out=$(__posh_git_echo_sync)
    [[ -n $out ]] && print SYMIN_OK || print SYMIN_EMPTY
) > "$TMP/symin.out"
assert "symlink pointing into repo renders status" grep -q SYMIN_OK "$TMP/symin.out"

outside_dir=$TMP/outside-real
mkdir -p "$outside_dir"
ln -s "$outside_dir" "$repo2/link-outside"
(
    cd "$repo2/link-outside"
    out=$(__posh_git_echo_sync)
    [[ -z $out ]] && print SYMOUT_OK || print "SYMOUT_BAD out=[$out]"
) > "$TMP/symout.out"
rm -f "$repo2/link-outside"
assert "symlink inside repo pointing outside renders empty" grep -q SYMOUT_OK "$TMP/symout.out"

# 10d) Invalid/broken/unreadable .git handling & detached HEAD ref: safety
mkdir -p "$repo2/empty-git-dir/.git" "$repo2/empty-git-dir/deep"
(
    cd "$repo2/empty-git-dir/deep"
    _posh_git_repo_key
    [[ $REPLY == "${repo2:A}/.git" ]] && print EMPTYGIT_OK || print "EMPTYGIT_BAD key=[$REPLY]"
) > "$TMP/emptygit.out"
assert "empty .git dir in subdir skips to parent real repo" grep -q EMPTYGIT_OK "$TMP/emptygit.out"

fake_gitdir=$TMP/fake-gitdir
mkdir -p "$fake_gitdir/objects"
print -r -- 'ref: refs/heads/main' > "$fake_gitdir/HEAD"
(
    cd "$fake_gitdir"
    _posh_git_repo_key && print "FAKE_BAD key=[$REPLY]" || print FAKE_OK
) > "$TMP/fake.out"
assert "dir with only HEAD and objects is not treated as gitdir" grep -q FAKE_OK "$TMP/fake.out"

broken_gitfile=$TMP/broken-gitfile
mkdir -p "$broken_gitfile"
print -r -- 'gitdir: /nonexistent/path/nowhere' > "$broken_gitfile/.git"
(
    cd "$broken_gitfile"
    out=$(__posh_git_echo_sync)
    [[ -z $out ]] && print BROKEN_OK || print "BROKEN_BAD out=[$out]"
) > "$TMP/broken.out"
assert "broken gitdir file renders empty" grep -q BROKEN_OK "$TMP/broken.out"

unreadable_dir=$TMP/unreadable-gitfile
mkdir -p "$unreadable_dir"
print -r -- 'gitdir: /tmp' > "$unreadable_dir/.git"
chmod 000 "$unreadable_dir/.git"
(
    cd "$unreadable_dir"
    err=$(_posh_git_repo_key 2>&1 >/dev/null || true)
    [[ -z $err ]] && print NOERR_OK || print "NOERR_BAD err=[$err]"
) > "$TMP/unreadable.out"
chmod 600 "$unreadable_dir/.git"
assert "unreadable .git file emits zero stderr" grep -q NOERR_OK "$TMP/unreadable.out"

detached_ref_check=$(cd "$fake_gitdir" && __posh_git_describe_detached "$fake_gitdir" "")
assert_eq "describe_detached never slices ref: line as SHA" "(unknown)" "$detached_ref_check"

# Untrusted/failing git (e.g. safe.directory dubious ownership) renders empty, never (ref: re)
(
    cd "$repo2/sub/deep"
    __posh_git() { return 128; }
    __POSH_CFG_ENABLE_GIT_STATUS=true __POSH_CFG_ENABLE_FILE_STATUS=true
    _POSH_GIT_SUPPORTS_STATUS_V2=true
    out=$(__posh_git_echo_sync_loaded_config)
    [[ -z $out ]] && print UNTRUSTED_OK || print "UNTRUSTED_BAD out=[$out]"
) > "$TMP/untrusted.out"
assert "failing git (e.g. dubious ownership) renders empty instead of (ref: re)" grep -q UNTRUSTED_OK "$TMP/untrusted.out"

# 10e) sh_word_split + ksh_arrays + sh_glob do not corrupt v2 counts
repo_shopt=$TMP/repo-shopt
mkdir -p "$repo_shopt"
git -C "$repo_shopt" init -q -b main
git -C "$repo_shopt" config user.email t@t
git -C "$repo_shopt" config user.name t
print 1 > "$repo_shopt/base.txt"
git -C "$repo_shopt" add base.txt
git -C "$repo_shopt" commit -qm init
print 2 > "$repo_shopt/staged.txt"
git -C "$repo_shopt" add staged.txt
print 3 > "$repo_shopt/a b c"
(
    setopt sh_word_split ksh_arrays sh_glob
    cd "$repo_shopt"
    __posh_git_detect_status_features
    __posh_git_load_config
    __posh_git_collect_prompt_state "$repo_shopt/.git"
    print -r -- "IDX=$__POSH_INDEX_ADDED WRK=$__POSH_FILES_ADDED"
) > "$TMP/shopt.out"
assert_eq "v2 counts stay accurate under sh_word_split/ksh_arrays/sh_glob" "IDX=1 WRK=1" "$(<"$TMP/shopt.out")"

# 10f) __posh_git_ps1 under promptsubst does not execute $(...) in branch name
repo_ps1=$TMP/repo-ps1
mkdir -p "$repo_ps1"
git -C "$repo_ps1" init -q -b 'x$(touch>PS1PWNED)'
git -C "$repo_ps1" config user.email t@t
git -C "$repo_ps1" config user.name t
print 1 > "$repo_ps1/a.txt"
git -C "$repo_ps1" add a.txt
git -C "$repo_ps1" commit -qm init
(
    setopt promptsubst
    cd "$repo_ps1"
    __posh_git_ps1 'PRE ' ' SUF'
    rendered=$(print -P -- "$PS1")
    [[ ! -e "$repo_ps1/PS1PWNED" ]] && print PS1_SAFE || print PS1_PWNED
    [[ $rendered == *'x$(touch>PS1PWNED)'* ]] && print PS1_TEXT_OK || print "PS1_TEXT_BAD rendered=[$rendered]"
) > "$TMP/ps1safe.out"
assert "__posh_git_ps1 does not execute command in branch under promptsubst" grep -q PS1_SAFE "$TMP/ps1safe.out"
assert "__posh_git_ps1 still renders literal branch text" grep -q PS1_TEXT_OK "$TMP/ps1safe.out"

# 10f2) includeIf.onbranch reflects branch switch immediately through async worker
inc_branch_cfg=$TMP/onbranch.gitconfig
print -r -- $'[bash]\n\tenableFileStatus = false' > "$inc_branch_cfg"
git -C "$repo4" config 'includeIf.onbranch:special-cfg.path' "$inc_branch_cfg"
(
    cd "$repo4"
    _posh_git_repo_key; key=$REPLY
    __posh_git_detect_status_features
    _posh_git_last_completed_at=0
    _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd _k; IFS= read -r -u $_posh_git_fd out1; exec {_posh_git_fd}<&-; _posh_git_fd=-1; _posh_git_job_pid=0
    git checkout -qb special-cfg
    _posh_git_last_completed_at=0
    _posh_git_start_job "$key" "$key" 2>/dev/null
    IFS= read -r -u $_posh_git_fd _k; IFS= read -r -u $_posh_git_fd out2; exec {_posh_git_fd}<&-; _posh_git_fd=-1; _posh_git_job_pid=0
    git checkout -q -
    git branch -qD special-cfg
    [[ $out1 == *'+1'* && $out2 != *'+1'* ]] && print ONBRANCH_OK || print "ONBRANCH_BAD out1=[$out1] out2=[$out2]"
) > "$TMP/onbranch.out"
git -C "$repo4" config --unset 'includeIf.onbranch:special-cfg.path'
assert "worker reflects includeIf.onbranch on branch switch" grep -q ONBRANCH_OK "$TMP/onbranch.out"

# 10f3) .git gitfile and commondir without trailing newline still resolve
no_nl_dir=$TMP/gitfile-no-nl
mkdir -p "$no_nl_dir"
printf 'gitdir: %s' "$repo2/.git" > "$no_nl_dir/.git"
(
    cd "$no_nl_dir"
    _posh_git_repo_key
    [[ $REPLY == "${repo2:A}/.git" ]] && print NONL_GITFILE_OK || print "NONL_GITFILE_BAD key=[$REPLY]"
) > "$TMP/nonl-gitfile.out"
assert ".git gitfile without trailing newline resolves" grep -q NONL_GITFILE_OK "$TMP/nonl-gitfile.out"

no_nl_wt=$TMP/wt-no-nl
no_nl_wt_git=$TMP/wt-no-nl-meta
mkdir -p "$no_nl_wt" "$no_nl_wt_git"
printf 'ref: refs/heads/main\n' > "$no_nl_wt_git/HEAD"
printf '%s' "$repo2/.git" > "$no_nl_wt_git/commondir"
printf 'gitdir: %s' "$no_nl_wt_git" > "$no_nl_wt/.git"
(
    cd "$no_nl_wt"
    _posh_git_repo_key
    [[ $REPLY == "${no_nl_wt_git:A}" ]] && print NONL_COMMON_OK || print "NONL_COMMON_BAD key=[$REPLY]"
) > "$TMP/nonl-common.out"
assert "commondir without trailing newline resolves" grep -q NONL_COMMON_OK "$TMP/nonl-common.out"

# 10g) Worker abnormal exit with pending refresh triggers follow-up instead of dropping
(
    cd "$repo4"
    _posh_git_repo_key; key=$REPLY
    _posh_git_display_key=$key
    _posh_git_job_key=$key
    _posh_git_job_git_dir=$key
    _posh_git_refresh_pending=true
    # Simulate an abnormal EOF pipe (empty result_key)
    exec {dead_fd}< <( : )
    _posh_git_fd=$dead_fd
    _posh_git_on_ready $dead_fd
    # Follow-up job must have been started (_posh_git_fd >= 0 and pending cleared)
    if (( _posh_git_fd >= 0 )) && [[ $_posh_git_refresh_pending == false ]]; then
        print FOLLOWUP_OK
        _posh_git_cancel_job
    else
        print "FOLLOWUP_BAD fd=$_posh_git_fd pending=$_posh_git_refresh_pending"
    fi
) > "$TMP/followup.out"
assert "abnormal worker exit launches pending follow-up refresh" grep -q FOLLOWUP_OK "$TMP/followup.out"

# 10h) Already-finished worker reaped/cancelled cleanly without calling kill_tree on exited PID
# Case 1: stay in repo past timeout; Case 2: leave repo; Case 3: shell exit (_posh_git_cancel_job)
(
    cd "$repo4"
    _posh_git_repo_key; key=$REPLY
    __posh_git_detect_status_features
    kill_calls=0
    _posh_git_kill_tree() { (( kill_calls++ )); }

    # Case 1: stay in repo past timeout -> harvested via reap, 0 kill_tree calls for old worker
    _posh_git_start_job "$key" "$key" 2>/dev/null
    sleep 0.25
    _posh_git_job_started_at=1
    _posh_git_async_refresh
    c1=$kill_calls
    # Wait for the newly spawned worker to finish too before Case 2
    sleep 0.25

    # Case 2: leave repo after worker finished -> _posh_git_clear_prompt_state -> _posh_git_cancel_job skips kill_tree
    cd "$TMP"
    _posh_git_async_refresh
    c2=$kill_calls

    # Case 3: shell exit (_posh_git_cancel_job) after worker finished -> skips kill_tree
    cd "$repo4"
    _posh_git_start_job "$key" "$key" 2>/dev/null
    sleep 0.25
    _posh_git_cancel_job
    c3=$kill_calls

    print -r -- "$c1:$c2:$c3"
) > "$TMP/reap.out"
assert_eq "finished worker never triggers kill_tree on timeout, leaving repo, or exit" "0:0:0" "$(<"$TMP/reap.out")"

# 10i) Hooks do not clobber user's global REPLY or reply
(
    cd "$repo4"
    REPLY=user_REPLY
    reply=(user_one user_two)
    _posh_git_async_refresh
    sleep 0.25
    _posh_git_cancel_job
    print -r -- "$REPLY|${(j:,:)reply}"
) > "$TMP/reply.out"
assert_eq "async hooks preserve user REPLY and reply" "user_REPLY|user_one,user_two" "$(<"$TMP/reply.out")"

# 10j) Plugin sources cleanly even when sh_glob is already enabled
(
    unfunction _posh_git_async_refresh
    setopt sh_glob
    source "$PLUGIN"
    (( $+functions[_posh_git_async_refresh] )) && print SHGLOB_SRC_OK
) > "$TMP/shglob-src.out" 2>&1
assert "plugin sources cleanly under pre-enabled sh_glob" grep -q SHGLOB_SRC_OK "$TMP/shglob-src.out"

print -r -- "----"
print -r -- "passed=$pass failed=$fail"
(( fail == 0 ))
