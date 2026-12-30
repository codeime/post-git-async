# zsh async git prompt support (posh-git style)
# Copyright (C) 2022 David Xu — Licensed under GPLv3+ <https://www.gnu.org/licenses/>
# Use `${POSH_GIT_ASYNC_PROMPT}` (zero forks) or `$(__posh_git_echo)` for async,
# or `__posh_git_echo_sync` for synchronous output.

zmodload zsh/datetime zsh/system zsh/zselect 2>/dev/null || true

: ${POSH_GIT_ASYNC_DISABLE_OMZ_GIT_PROMPT:=true}
: ${POSH_GIT_ASYNC_DEBOUNCE_SECONDS:=0.25}
: ${POSH_GIT_ASYNC_TIMEOUT_SECONDS:=5}

if [[ $POSH_GIT_ASYNC_DISABLE_OMZ_GIT_PROMPT == true ]]; then
    (( $+functions[git_prompt_info] )) && git_prompt_info() { :; }
    (( $+functions[git_prompt_status] )) && git_prompt_status() { :; }
    (( $+functions[git_prompt_ahead] )) && git_prompt_ahead() { :; }
fi

# Pre-encoded ANSI prompt escapes (no runtime `echo` backslash interpretation).
__POSH_COLOR_DEFAULT=$'%{\e[m%}'           __POSH_COLOR_RESET=$'%{\e[0m%}'
__POSH_COLOR_RED=$'%{\e[0;31m%}'           __POSH_COLOR_GREEN=$'%{\e[0;32m%}'
__POSH_COLOR_BRIGHT_RED=$'%{\e[0;91m%}'    __POSH_COLOR_BRIGHT_GREEN=$'%{\e[0;92m%}'
__POSH_COLOR_BRIGHT_YELLOW=$'%{\e[0;93m%}' __POSH_COLOR_BRIGHT_CYAN=$'%{\e[0;96m%}'

__posh_color_value() { REPLY="%{$1%}"; }
__posh_color() { print -r -- "%{$1%}"; }
__posh_git() { GIT_OPTIONAL_LOCKS=0 command git "$@"; }

# -----------------------------------------------------------------------------
# Capability detection & config loading
# -----------------------------------------------------------------------------

__posh_git_detect_status_features() {
    local git_path=${commands[git]-}
    [[ -n ${_POSH_GIT_STATUS_FEATURES_DETECTED-} && $git_path == ${_POSH_GIT_FEATURE_GIT_PATH-} ]] && return
    local help=$(__posh_git status -h 2>&1) || true
    [[ $help == *'--[no-]porcelain[=<version>]'* ]] && _POSH_GIT_SUPPORTS_STATUS_V2=true || _POSH_GIT_SUPPORTS_STATUS_V2=false
    [[ $help == *'--[no-]show-stash'* ]] && _POSH_GIT_SUPPORTS_SHOW_STASH=true || _POSH_GIT_SUPPORTS_SHOW_STASH=false
    _POSH_GIT_FEATURE_GIT_PATH=$git_path
    _POSH_GIT_STATUS_FEATURES_DETECTED=true
}

__posh_git_parse_bool() {
    case $1 in
        [Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|[Oo][Nn]|1) REPLY=true ;;
        [Ff][Aa][Ll][Ss][Ee]|[Nn][Oo]|[Oo][Ff][Ff]|0) REPLY=false ;;
        *) REPLY=$2 ;;
    esac
}

__posh_git_load_config() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local record key val
    __POSH_CFG_ENABLE_GIT_STATUS=true       __POSH_CFG_BRANCH_BEHIND_AND_AHEAD_DISPLAY=full
    __POSH_CFG_ENABLE_FILE_STATUS=true      __POSH_CFG_SHOW_STATUS_WHEN_ZERO=false
    __POSH_CFG_ENABLE_STASH_STATUS=true     __POSH_CFG_ENABLE_STATUS_SYMBOL=true
    __POSH_CFG_CUSTOM_UPSTREAM=false        __POSH_CFG_SHOW_UPSTREAM_CONFIGURED=false
    __POSH_CFG_DESCRIBE_STYLE=              __POSH_CFG_SHOW_UPSTREAM=
    __POSH_CFG_SVN_URL_PATTERN=             __POSH_CFG_LOADED=true
    __POSH_CFG_SVN_REMOTE=()

    while IFS= read -r -d '' record; do
        key=${record%%$'\n'*}; val=${record#*$'\n'}; [[ $key == $record ]] && val=
        case $key in
            bash.enablegitstatus)             __posh_git_parse_bool "$val" true;  __POSH_CFG_ENABLE_GIT_STATUS=$REPLY ;;
            bash.branchbehindandaheaddisplay) __POSH_CFG_BRANCH_BEHIND_AND_AHEAD_DISPLAY=$val ;;
            bash.enablefilestatus)            __posh_git_parse_bool "$val" true;  __POSH_CFG_ENABLE_FILE_STATUS=$REPLY ;;
            bash.showstatuswhenzero)          __posh_git_parse_bool "$val" false; __POSH_CFG_SHOW_STATUS_WHEN_ZERO=$REPLY ;;
            bash.enablestashstatus)           __posh_git_parse_bool "$val" true;  __POSH_CFG_ENABLE_STASH_STATUS=$REPLY ;;
            bash.enablestatussymbol)          __posh_git_parse_bool "$val" true;  __POSH_CFG_ENABLE_STATUS_SYMBOL=$REPLY ;;
            bash.describestyle)               __POSH_CFG_DESCRIBE_STYLE=$val ;;
            bash.showupstream)                __POSH_CFG_CUSTOM_UPSTREAM=true __POSH_CFG_SHOW_UPSTREAM=$val __POSH_CFG_SHOW_UPSTREAM_CONFIGURED=true ;;
            svn-remote.*.url)                 __POSH_CFG_CUSTOM_UPSTREAM=true; __POSH_CFG_SVN_REMOTE+=("$val"); __POSH_CFG_SVN_URL_PATTERN+="\\|$val" ;;
        esac
    done < <(__posh_git config -z --get-regexp '^(bash\.(enablegitstatus|branchbehindandaheaddisplay|enablefilestatus|showstatuswhenzero|enablestashstatus|enablestatussymbol|describestyle|showupstream)|svn-remote\..*\.url)$' 2>/dev/null)
}

# -----------------------------------------------------------------------------
# Pure-Zsh physical-path gitdir discovery (zero forks on repos, worktrees,
# submodules, bare repos, .git dirs, symlinks, and non-Git dirs)
# -----------------------------------------------------------------------------

# Matches Git's setup.c:is_git_directory() for files, reftable, and worktree layouts.
_posh_git_is_gitdir() {
    [[ -f $1/HEAD ]] || return 1
    [[ -d $1/objects && ( -d $1/refs || -d $1/reftable ) ]] && return 0
    if [[ -f $1/commondir ]]; then
        local c=
        { IFS= read -r c < "$1/commondir"; } 2>/dev/null || true
        c=${c%$'\r'}; [[ -n $c ]] || return 1
        [[ $c == /* ]] || c="$1/$c"
        [[ -d $c/objects && ( -d $c/refs || -d $c/reftable ) ]] && return 0
    fi
    return 1
}

__posh_gitdir_value() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    REPLY= _posh_git_in_gitdir=false
    if [[ -n ${1-} ]]; then [[ -d $1/.git ]] && REPLY="$1/.git" || REPLY=$1; [[ -n $REPLY ]]; return; fi
    if [[ -n ${__posh_git_dir-} ]]; then REPLY=$__posh_git_dir; [[ -n $REPLY ]]; return; fi
    if [[ -n ${GIT_DIR-} ]]; then [[ -d $GIT_DIR ]] || return 1; REPLY=$GIT_DIR; return 0; fi
    if [[ -n ${GIT_WORK_TREE-} || -n ${GIT_CEILING_DIRECTORIES-} || -n ${GIT_COMMON_DIR-} ]]; then
        REPLY=$(__posh_git rev-parse --git-dir 2>/dev/null); [[ -n $REPLY ]]; return
    fi

    # Walk physical path (${PWD:A}) to match Git's symlink resolution.
    local d=${PWD:A} line target
    [[ -d $d ]] || return 1
    while true; do
        if [[ -d $d/.git ]] && _posh_git_is_gitdir "$d/.git"; then
            REPLY="$d/.git"; return 0
        elif [[ -f $d/.git ]]; then
            # A regular `.git` gitfile terminates discovery even if invalid/unreadable.
            line=
            { IFS= read -r line < "$d/.git"; } 2>/dev/null || true
            line=${line%$'\r'}; [[ $line == 'gitdir: '* ]] || return 1
            target=${line#'gitdir: '}; [[ -n $target ]] || return 1
            [[ $target == /* ]] || target="$d/$target"
            _posh_git_is_gitdir "$target" || return 1
            REPLY=$target; return 0
        elif _posh_git_is_gitdir "$d"; then
            REPLY=$d _posh_git_in_gitdir=true; return 0
        fi
        [[ $d == / ]] && return 1
        d=${d:h}
    done
}

__posh_gitdir() { __posh_gitdir_value "$@" && print -r -- "$REPLY"; }
_posh_git_repo_key() { __posh_gitdir_value || return 1; REPLY=${REPLY:A}; }

# -----------------------------------------------------------------------------
# State collection
# -----------------------------------------------------------------------------

__posh_git_reset_counters() {
    (( __POSH_INDEX_ADDED = __POSH_INDEX_MODIFIED = __POSH_INDEX_DELETED = __POSH_INDEX_UNMERGED = 0 ))
    (( __POSH_FILES_ADDED = __POSH_FILES_MODIFIED = __POSH_FILES_DELETED = __POSH_FILES_UNMERGED = 0 ))
}

__posh_git_tally_xy() {
    case ${1[1]} in
        A)       (( __POSH_INDEX_ADDED++ )) ;;
        M|T|R|C) (( __POSH_INDEX_MODIFIED++ )) ;;
        D)       (( __POSH_INDEX_DELETED++ )) ;;
        U)       (( __POSH_INDEX_UNMERGED++ )) ;;
    esac
    case ${1[2]} in
        A|\?) (( __POSH_FILES_ADDED++ )) ;;
        M|T)  (( __POSH_FILES_MODIFIED++ )) ;;
        D)    (( __POSH_FILES_DELETED++ )) ;;
        U)    (( __POSH_FILES_UNMERGED++ )) ;;
    esac
}

__posh_git_load_stash_state() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    $__POSH_CFG_ENABLE_STASH_STATUS || return 0
    local count
    if count=$(__posh_git rev-list --walk-reflogs --count refs/stash 2>/dev/null); then
        [[ $count == <-> ]] && (( count > 0 )) \
            && { __POSH_STATE_HAS_STASH=true __POSH_STATE_STASH_COUNT=$count; } \
            || { __POSH_STATE_HAS_STASH=false __POSH_STATE_STASH_COUNT=0; }
        return 0
    fi
    __posh_git rev-parse --verify refs/stash >/dev/null 2>&1 || { __POSH_STATE_HAS_STASH=false __POSH_STATE_STASH_COUNT=0; return 0; }
    local -a entries; entries=(${(f)"$(__posh_git rev-list --walk-reflogs refs/stash 2>/dev/null)"})
    __POSH_STATE_HAS_STASH=true __POSH_STATE_STASH_COUNT=$(( ${#entries} > 0 ? ${#entries} : 1 ))
}

__posh_git_describe_detached() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local g=$1 oid=$2 style=${__POSH_CFG_DESCRIBE_STYLE:-${GIT_PS1_DESCRIBESTYLE-default}} ref= head_line=
    case $style in
        contains) ref=$(__posh_git describe --contains HEAD 2>/dev/null) ;;
        branch)   ref=$(__posh_git describe --contains --all HEAD 2>/dev/null) ;;
        describe) ref=$(__posh_git describe HEAD 2>/dev/null) ;;
        *)        ref=$(__posh_git describe --tags --exact-match HEAD 2>/dev/null) ;;
    esac || ref=
    [[ -z $ref ]] && ref=${${oid[1,7]}:-$(__posh_git rev-parse --short HEAD 2>/dev/null)}
    if [[ -z $ref && -n $g && -r $g/HEAD ]]; then
        { IFS= read -r head_line < "$g/HEAD"; } 2>/dev/null
        # Only slice raw hex OIDs; never treat `ref: refs/heads/...` as a SHA.
        [[ $head_line == [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]* ]] && ref=${head_line[1,7]}
    fi
    print -r -- "(${ref:-unknown})"
}

__posh_git_detect_rebase_state() {
    local g=$1 step= total=
    __POSH_STATE_REBASE= __POSH_STATE_BRANCH= __POSH_STATE_BRANCH_OID=
    if [[ -d $g/rebase-merge ]]; then
        [[ -r $g/rebase-merge/head-name ]] && __POSH_STATE_BRANCH=$(<"$g/rebase-merge/head-name")
        [[ -r $g/rebase-merge/msgnum ]]    && step=$(<"$g/rebase-merge/msgnum")
        [[ -r $g/rebase-merge/end ]]       && total=$(<"$g/rebase-merge/end")
        [[ -f $g/rebase-merge/interactive ]] && __POSH_STATE_REBASE='|REBASE-i' || __POSH_STATE_REBASE='|REBASE-m'
    elif [[ -d $g/rebase-apply ]]; then
        [[ -r $g/rebase-apply/next ]] && step=$(<"$g/rebase-apply/next")
        [[ -r $g/rebase-apply/last ]] && total=$(<"$g/rebase-apply/last")
        if [[ -f $g/rebase-apply/rebasing ]]; then __POSH_STATE_REBASE='|REBASE'
        elif [[ -f $g/rebase-apply/applying ]]; then __POSH_STATE_REBASE='|AM'
        else __POSH_STATE_REBASE='|AM/REBASE'
        fi
    elif [[ -f $g/MERGE_HEAD ]]; then       __POSH_STATE_REBASE='|MERGING'
    elif [[ -f $g/CHERRY_PICK_HEAD ]]; then __POSH_STATE_REBASE='|CHERRY-PICKING'
    elif [[ -f $g/REVERT_HEAD ]]; then      __POSH_STATE_REBASE='|REVERTING'
    elif [[ -f $g/BISECT_LOG ]]; then       __POSH_STATE_REBASE='|BISECTING'
    fi
    [[ -n $step && -n $total ]] && __POSH_STATE_REBASE+=" $step/$total"
}

__posh_git_detect_repo_context() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local out; out=$(__posh_git rev-parse --is-inside-git-dir --is-bare-repository --is-inside-work-tree 2>/dev/null) || return 1
    local -a v; v=(${(f)out})
    [[ ${v[1]-} == true ]] && __POSH_STATE_INSIDE_GIT_DIR=true   || __POSH_STATE_INSIDE_GIT_DIR=false
    [[ ${v[2]-} == true ]] && __POSH_STATE_IS_BARE_REPO=true     || __POSH_STATE_IS_BARE_REPO=false
    [[ ${v[3]-} == true ]] && __POSH_STATE_INSIDE_WORK_TREE=true || __POSH_STATE_INSIDE_WORK_TREE=false
}

__posh_git_ps1_upstream_divergence() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local upstream=git legacy= rc=0 option show_upstream=${GIT_PS1_SHOWUPSTREAM-} svn_url_pattern= output
    local -a svn_remote; svn_remote=()
    __POSH_BRANCH_AHEAD_BY=0 __POSH_BRANCH_BEHIND_BY=0

    [[ ${__POSH_CFG_LOADED-} == true ]] || __posh_git_load_config
    if [[ $__POSH_CFG_SHOW_UPSTREAM_CONFIGURED == true ]]; then
        show_upstream=$__POSH_CFG_SHOW_UPSTREAM
        [[ -z $show_upstream ]] && return 0
    fi
    (( ${#__POSH_CFG_SVN_REMOTE} )) && { svn_remote=("${__POSH_CFG_SVN_REMOTE[@]}"); svn_url_pattern=$__POSH_CFG_SVN_URL_PATTERN; upstream=svn+git; }
    for option in ${=show_upstream}; do
        case $option in
            git|svn) upstream=$option ;;
            legacy)  legacy=1 ;;
        esac
    done

    if [[ $upstream == git ]]; then
        upstream='@{upstream}'
    elif [[ $upstream == svn* ]]; then
        local -a svn_up; svn_up=($(__posh_git log --first-parent -1 --grep="^git-svn-id: \(${svn_url_pattern#??}\)" 2>/dev/null))
        if (( ${#svn_up} >= 2 )); then
            local u=${svn_up[-2]%@*} r
            for r in "${svn_remote[@]}"; do u=${u#$r}; done
            upstream=${${u#/}:-${GIT_SVN_ID:-git-svn}}
        elif [[ $upstream == svn+git ]]; then
            upstream='@{upstream}'
        fi
    fi

    if [[ -z $legacy ]]; then
        local behind=0 ahead=0
        output=$(__posh_git rev-list --count --left-right "${upstream}...HEAD" 2>/dev/null); rc=$?
        IFS=$' \t\n' read -r behind ahead <<< "$output"
        [[ $behind == <-> ]] && __POSH_BRANCH_BEHIND_BY=$behind
        [[ $ahead == <-> ]]  && __POSH_BRANCH_AHEAD_BY=$ahead
    else
        output=$(__posh_git rev-list --left-right "${upstream}...HEAD" 2>/dev/null); rc=$?
        local -a lines; lines=(${(f)output})
        (( __POSH_BRANCH_BEHIND_BY = ${#${(@M)lines:#<*}} ))
        (( __POSH_BRANCH_AHEAD_BY  = ${#${(@M)lines:#>*}} ))
    fi
    return $rc
}

__posh_git_collect_status_v2() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local g=$1 out rec branch_head= has_upstream=false ab_a ab_b st_n
    local -a records changed cmd; cmd=(status --porcelain=v2 --branch --untracked-files=all -z)
    local -i i n header_end=0

    $__POSH_CFG_ENABLE_STASH_STATUS && [[ ${_POSH_GIT_SUPPORTS_SHOW_STASH-} == true ]] && cmd+=(--show-stash)
    out=$(__posh_git "${cmd[@]}" 2>/dev/null)
    records=("${(@ps:\0:)out}")
    out=
    n=${#records}
    (( n > 0 )) && [[ -z ${records[n]} ]] && { records[n]=(); (( n-- )); }

    # Headers only appear contiguously at the top; stop on first non-header so
    # a crafted rename origPath starting with `# ` can never forge headers.
    for (( i=1; i <= n; i++ )); do
        rec=${records[i]}
        [[ $rec == '# '* ]] || break
        header_end=$i
        case $rec in
            '# branch.head '*)     branch_head=${rec#'# branch.head '} ;;
            '# branch.oid '*)      __POSH_STATE_BRANCH_OID=${rec#'# branch.oid '}
                                   [[ $__POSH_STATE_BRANCH_OID == '(initial)' ]] && __POSH_STATE_BRANCH_OID= ;;
            '# branch.upstream '*) has_upstream=true ;;
            '# branch.ab '*)
                ab_a=${${rec#'# branch.ab +'}%% -*} ab_b=${rec##* -}
                if [[ $ab_a == <-> && $ab_b == <-> ]]; then
                    __POSH_BRANCH_AHEAD_BY=$ab_a __POSH_BRANCH_BEHIND_BY=$ab_b __POSH_STATE_DIVERGENCE_RETURN_CODE=0 has_upstream=true
                fi
                ;;
            '# stash '*)
                st_n=${rec#'# stash '}
                [[ $st_n == <-> ]] && __POSH_STATE_STASH_COUNT=$st_n __POSH_STATE_HAS_STASH=true
                ;;
        esac
    done
    [[ -z $branch_head ]] && return 1

    if (( ${#${(@M)records:#2 *}} )); then
        for (( i=header_end + 1; i <= n; i++ )); do
            rec=${records[i]}
            case $rec in
                [1u]\ *) __posh_git_tally_xy "${rec[3,4]}" ;;
                2\ *)    __posh_git_tally_xy "${rec[3,4]}"; (( i++ )) ;;
                \?\ *)   (( __POSH_FILES_ADDED++ )) ;;
            esac
        done
    else
        # Fast path: C-level array pattern counting (zero shell loops).
        (( __POSH_FILES_ADDED = ${#${(@M)records:#\? *}} ))
        changed=("${(@M)records:#[1u] *}")
        if (( ${#changed} )); then
            (( __POSH_INDEX_ADDED    = ${#${(@M)changed:#? A? *}} ))
            (( __POSH_INDEX_MODIFIED = ${#${(@M)changed:#? [MTRC]? *}} ))
            (( __POSH_INDEX_DELETED  = ${#${(@M)changed:#? D? *}} ))
            (( __POSH_INDEX_UNMERGED = ${#${(@M)changed:#? U? *}} ))
            (( __POSH_FILES_ADDED   += ${#${(@M)changed:#? ?[A?] *}} ))
            (( __POSH_FILES_MODIFIED = ${#${(@M)changed:#? ?[MT] *}} ))
            (( __POSH_FILES_DELETED  = ${#${(@M)changed:#? ?D *}} ))
            (( __POSH_FILES_UNMERGED = ${#${(@M)changed:#? ?U *}} ))
        fi
    fi

    # Preserve branch name from rebase-merge/head-name when rebasing.
    if [[ -z $__POSH_STATE_BRANCH ]]; then
        [[ $branch_head == '(detached)' ]] \
            && __POSH_STATE_BRANCH=$(__posh_git_describe_detached "$g" "$__POSH_STATE_BRANCH_OID") \
            || __POSH_STATE_BRANCH="refs/heads/$branch_head"
    fi

    if $__POSH_CFG_CUSTOM_UPSTREAM; then
        __posh_git_ps1_upstream_divergence; __POSH_STATE_DIVERGENCE_RETURN_CODE=$?
    elif ! $has_upstream; then
        __POSH_STATE_DIVERGENCE_RETURN_CODE=1
    fi
    $__POSH_CFG_ENABLE_STASH_STATUS && ! $__POSH_STATE_HAS_STASH && [[ ${_POSH_GIT_SUPPORTS_SHOW_STASH-} != true ]] && __posh_git_load_stash_state
    return 0
}

__posh_git_collect_status_v1() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local rec _unused
    if $__POSH_STATE_INSIDE_WORK_TREE; then
        __posh_git_load_stash_state
        __posh_git_ps1_upstream_divergence; __POSH_STATE_DIVERGENCE_RETURN_CODE=$?
    fi
    $__POSH_CFG_ENABLE_FILE_STATUS || return 0
    while IFS= read -r -d '' rec; do
        if [[ ${rec[1,2]} == '??' ]]; then
            (( __POSH_FILES_ADDED++ ))
        else
            __posh_git_tally_xy "${rec[1,2]}"
            [[ ${rec[1]} == [RC] ]] && IFS= read -r -d '' -u 0 _unused
        fi
    done < <(__posh_git status --porcelain=v1 --untracked-files=all -z 2>/dev/null)
}

__posh_git_collect_prompt_state() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local g=$1
    __POSH_STATE_HAS_STASH=false __POSH_STATE_STASH_COUNT=0 __POSH_STATE_IS_BARE=
    __POSH_STATE_DIVERGENCE_RETURN_CODE=1 __POSH_BRANCH_AHEAD_BY=0 __POSH_BRANCH_BEHIND_BY=0
    __posh_git_reset_counters
    __posh_git_detect_rebase_state "$g"

    if ! $__POSH_CFG_ENABLE_FILE_STATUS; then
        __posh_git_detect_repo_context || return 1
        $__POSH_STATE_INSIDE_WORK_TREE && { __posh_git_ps1_upstream_divergence; __POSH_STATE_DIVERGENCE_RETURN_CODE=$?; }
    elif [[ ${_POSH_GIT_SUPPORTS_STATUS_V2-} == true ]] && __posh_git_collect_status_v2 "$g"; then
        __POSH_STATE_INSIDE_GIT_DIR=false __POSH_STATE_IS_BARE_REPO=false __POSH_STATE_INSIDE_WORK_TREE=true
    else
        __posh_git_detect_repo_context || return 1
        __posh_git_collect_status_v1
    fi

    if [[ -z $__POSH_STATE_BRANCH ]]; then
        __POSH_STATE_BRANCH=$(__posh_git symbolic-ref HEAD 2>/dev/null) \
            || __POSH_STATE_BRANCH=$(__posh_git_describe_detached "$g" "$(__posh_git rev-parse --short HEAD 2>/dev/null)")
    fi
    $__POSH_STATE_INSIDE_GIT_DIR && { $__POSH_STATE_IS_BARE_REPO && __POSH_STATE_IS_BARE='BARE:' || __POSH_STATE_BRANCH='GIT_DIR!'; }
    return 0
}

# -----------------------------------------------------------------------------
# Prompt rendering & synchronous API
# -----------------------------------------------------------------------------

__posh_git_render_prompt() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local sym_eq= sym_up= sym_dn= sym_ud= sym_warn=
    $__POSH_CFG_ENABLE_STATUS_SYMBOL && sym_eq=$' \xE2\x89\xA1' sym_up=$' \xE2\x86\x91' sym_dn=$' \xE2\x86\x93' sym_ud=$'\xE2\x86\x95' sym_warn=' ?'

    # Defense-in-depth: validate numeric state before arithmetic evaluation.
    [[ $__POSH_BRANCH_BEHIND_BY == <-> ]] || __POSH_BRANCH_BEHIND_BY=0
    [[ $__POSH_BRANCH_AHEAD_BY == <-> ]]  || __POSH_BRANCH_AHEAD_BY=0
    [[ $__POSH_STATE_DIVERGENCE_RETURN_CODE == <-> ]] || __POSH_STATE_DIVERGENCE_RETURN_CODE=1

    # Escape `%` so branch names like `feat/100%` never trigger Zsh prompt expansion.
    local branch="$__POSH_STATE_IS_BARE${__POSH_STATE_BRANCH##refs/heads/}" disp=$__POSH_CFG_BRANCH_BEHIND_AND_AHEAD_DISPLAY
    branch=${branch//\%/%%}
    local out="${__POSH_COLOR_BRIGHT_YELLOW}["

    if (( __POSH_BRANCH_BEHIND_BY > 0 && __POSH_BRANCH_AHEAD_BY > 0 )); then
        out+="${__POSH_COLOR_BRIGHT_YELLOW}${branch}"
        case $disp in
            full)    out+="${sym_dn}${__POSH_BRANCH_BEHIND_BY}${sym_up}${__POSH_BRANCH_AHEAD_BY}" ;;
            compact) out+=" ${__POSH_BRANCH_BEHIND_BY}${sym_ud}${__POSH_BRANCH_AHEAD_BY}" ;;
            *)       out+=" ${sym_ud}" ;;
        esac
    elif (( __POSH_BRANCH_BEHIND_BY > 0 )); then
        out+="${__POSH_COLOR_BRIGHT_RED}${branch}${sym_dn}"; [[ $disp == full || $disp == compact ]] && out+=$__POSH_BRANCH_BEHIND_BY
    elif (( __POSH_BRANCH_AHEAD_BY > 0 )); then
        out+="${__POSH_COLOR_BRIGHT_GREEN}${branch}${sym_up}"; [[ $disp == full || $disp == compact ]] && out+=$__POSH_BRANCH_AHEAD_BY
    elif (( __POSH_STATE_DIVERGENCE_RETURN_CODE )); then
        out+="${__POSH_COLOR_BRIGHT_CYAN}${branch}${sym_warn}"
    else
        out+="${__POSH_COLOR_BRIGHT_CYAN}${branch}${sym_eq}"
    fi
    out+="${__POSH_STATE_REBASE:+${__POSH_COLOR_RESET}${__POSH_STATE_REBASE}}"

    if $__POSH_CFG_ENABLE_FILE_STATUS; then
        local -i idx=$(( __POSH_INDEX_ADDED + __POSH_INDEX_MODIFIED + __POSH_INDEX_DELETED + __POSH_INDEX_UNMERGED ))
        local -i wrk=$(( __POSH_FILES_ADDED + __POSH_FILES_MODIFIED + __POSH_FILES_DELETED + __POSH_FILES_UNMERGED ))

        (( idx )) || $__POSH_CFG_SHOW_STATUS_WHEN_ZERO && out+="${__POSH_COLOR_GREEN} +${__POSH_INDEX_ADDED} ~${__POSH_INDEX_MODIFIED} -${__POSH_INDEX_DELETED}"
        (( __POSH_INDEX_UNMERGED )) && out+=" ${__POSH_COLOR_GREEN}!${__POSH_INDEX_UNMERGED}"
        (( idx )) && { (( wrk )) || $__POSH_CFG_SHOW_STATUS_WHEN_ZERO; } && out+="${__POSH_COLOR_BRIGHT_YELLOW} |"
        (( wrk )) || $__POSH_CFG_SHOW_STATUS_WHEN_ZERO && out+="${__POSH_COLOR_RED} +${__POSH_FILES_ADDED} ~${__POSH_FILES_MODIFIED} -${__POSH_FILES_DELETED}"
        (( __POSH_FILES_UNMERGED )) && out+=" ${__POSH_COLOR_RED}!${__POSH_FILES_UNMERGED}"

        if (( wrk )); then   out+="${__POSH_COLOR_RED} !${__POSH_COLOR_DEFAULT}"
        elif (( idx )); then out+="${__POSH_COLOR_BRIGHT_CYAN} ~${__POSH_COLOR_DEFAULT}"
        else                 out+="${__POSH_COLOR_DEFAULT}${__POSH_COLOR_DEFAULT}"
        fi
        $__POSH_CFG_ENABLE_STASH_STATUS && $__POSH_STATE_HAS_STASH && out+="${__POSH_COLOR_DEFAULT} ${__POSH_COLOR_BRIGHT_RED}(${__POSH_STATE_STASH_COUNT})"
    fi
    print -r -- "${out}${__POSH_COLOR_BRIGHT_YELLOW}]${__POSH_COLOR_DEFAULT}"
}

__posh_git_echo_sync_loaded_config() {
    $__POSH_CFG_ENABLE_GIT_STATUS || return 0
    local g=${1-}
    if [[ -z $g ]]; then __posh_gitdir_value || return 0; g=$REPLY; fi
    __posh_git_collect_prompt_state "$g" || return 0
    __posh_git_render_prompt
}

__posh_git_echo_sync() { __posh_git_detect_status_features; __posh_git_load_config; __posh_git_echo_sync_loaded_config; }

__posh_git_ps1() {
    local pre=$1 suf=$2 gpre= gsuf=
    case $# in
        2) ;;
        4) gpre=$3 gsuf=$4 ;;
        *) print -ru2 -- "__posh_git_ps1: bad number of arguments"; return 1 ;;
    esac
    _posh_git_ps1_status=$(__posh_git_echo_sync)
    if [[ -z $_posh_git_ps1_status ]]; then
        PS1="$pre$suf"
    elif [[ -o promptsubst ]]; then
        # Reference variable instead of interpolating raw branch text into PS1.
        PS1="${pre}${gpre}\${_posh_git_ps1_status}${gsuf}${suf}"
    else
        PS1="${pre}${gpre}${_posh_git_ps1_status}${gsuf}${suf}"
    fi
}

# -----------------------------------------------------------------------------
# Async engine (zero temp files: anonymous pipe + zle -F + zselect debounce)
# -----------------------------------------------------------------------------

typeset -g POSH_GIT_ASYNC_PROMPT="" _posh_git_result="" _posh_git_result_key=""
typeset -g _posh_git_job_key="" _posh_git_job_git_dir="" _posh_git_result_file=""
typeset -g _posh_git_display_key="" _posh_git_last_completed_key="" _posh_git_ps1_status=""
typeset -g _posh_git_refresh_pending=false _posh_git_refresh_deferred=false
typeset -gi _posh_git_job_pid=0 _posh_git_fd=-1
typeset -gF _posh_git_job_started_at=0 _posh_git_last_completed_at=0 _posh_git_hint_checked_at=0

_posh_git_sync_prompt_var() {
    [[ -n $_posh_git_display_key && $_posh_git_display_key == $_posh_git_result_key ]] \
        && POSH_GIT_ASYNC_PROMPT=$_posh_git_result || POSH_GIT_ASYNC_PROMPT=
}

_posh_git_child_pids() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local parent=$1 line out; local -a fields; reply=()
    if (( $+commands[pgrep] )); then
        out=$(command pgrep -P "$parent" 2>/dev/null)
        (( $? <= 1 )) && { reply=(${(f)out}); return; }
    fi
    for line in ${(f)"$(command ps -A -o pid= -o ppid= 2>/dev/null)"}; do
        fields=(${=line}); [[ ${fields[2]-} == $parent ]] && reply+=($fields[1])
    done
}

_posh_git_kill_tree() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local root=$1 sig=${2:-TERM} pid
    kill -0 "$root" 2>/dev/null || return 0
    local -a all queue reply; all=(); queue=($root)
    while (( ${#queue} )); do
        pid=$queue[1]; shift queue
        kill -STOP "$pid" 2>/dev/null || continue
        all+=($pid); _posh_git_child_pids "$pid"
        (( ${#reply} )) && queue+=($reply)
    done
    for pid in $all; do kill -"$sig" "$pid" 2>/dev/null; done
    for pid in $all; do kill -CONT "$pid" 2>/dev/null; done
}

_posh_git_cancel_job() {
    local REPLY; local -a reply
    if (( _posh_git_job_pid )); then
        # Skip signaling if the worker already finished writing or closed the pipe.
        if ! { (( _posh_git_fd >= 0 && $+builtins[zselect] )) && zselect -t 0 -r $_posh_git_fd 2>/dev/null; }; then
            _posh_git_kill_tree $_posh_git_job_pid TERM
        fi
    fi
    if (( _posh_git_fd >= 0 )); then
        zle -F $_posh_git_fd 2>/dev/null || true
        exec {_posh_git_fd}<&-
    fi
    _posh_git_job_pid=0 _posh_git_fd=-1 _posh_git_job_started_at=0
    _posh_git_job_key="" _posh_git_job_git_dir=""
    _posh_git_refresh_pending=false _posh_git_refresh_deferred=false
}

_posh_git_clear_prompt_state() {
    _posh_git_display_key=""; _posh_git_cancel_job
    _posh_git_result="" _posh_git_result_key="" _posh_git_last_completed_key="" POSH_GIT_ASYNC_PROMPT=
}

_posh_git_start_job() {
    setopt localoptions nobgnice nomonitor noshwordsplit noksharrays noshglob noglobsubst
    local REPLY job_key=$1 git_dir=${2:-$1}; local -a reply
    local -F scan_not_before=${EPOCHREALTIME:-0}
    if (( scan_not_before > 0 && _posh_git_last_completed_at > 0 )) && [[ $_posh_git_last_completed_key == $job_key ]]; then
        local -F debounce_until=$(( _posh_git_last_completed_at + POSH_GIT_ASYNC_DEBOUNCE_SECONDS ))
        (( debounce_until > scan_not_before )) && scan_not_before=$debounce_until
    fi

    exec {_posh_git_fd}< <(
        (( ${+sysparams[pid]} )) && print -r -- "$sysparams[pid]" || print -r -- "$(command sh -c 'echo $PPID')"
        local -F delay=$(( scan_not_before - ${EPOCHREALTIME:-0} ))
        if (( delay > 0 )); then
            if (( $+builtins[zselect] )); then
                local -i cs=$(( delay * 100 + 1 ))
                zselect -t $cs 2>/dev/null || true
            else
                LC_NUMERIC=C command sleep "$delay" 2>/dev/null || true
            fi
        fi
        # Always reload config inside worker so include/includeIf/env/worktree
        # changes are never masked by a stale parent cache.
        __posh_git_load_config
        local out=
        $__POSH_CFG_ENABLE_GIT_STATUS && out=$(__posh_git_echo_sync_loaded_config "$git_dir" 2>/dev/null)
        # Single atomic write (< PIPE_BUF) so the pipe becomes readable only with the full payload.
        printf '%s\n%s\n' "$job_key" "$out"
    ) || return 1

    IFS= read -r -u $_posh_git_fd _posh_git_job_pid || _posh_git_job_pid=0
    _posh_git_job_key=$job_key _posh_git_job_git_dir=$git_dir _posh_git_job_started_at=$scan_not_before
    zle -F $_posh_git_fd _posh_git_on_ready 2>/dev/null || true
}

__posh_git_echo() {
    [[ -n $_posh_git_display_key && $_posh_git_display_key == $_posh_git_result_key ]] && print -r -- "$_posh_git_result"
}

_posh_git_on_ready() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local REPLY fd=$1 mode=${2-} result_key next_result followup_git_dir= job_key= should_reset=false
    local -a reply; local -F started_at=0
    IFS= read -r -u $fd result_key || result_key=
    IFS= read -r -u $fd next_result || next_result=
    zle -F $fd 2>/dev/null || true
    exec {fd}<&-

    if (( fd == _posh_git_fd )); then
        followup_git_dir=$_posh_git_job_git_dir job_key=$_posh_git_job_key started_at=$_posh_git_job_started_at
        _posh_git_job_pid=0 _posh_git_fd=-1 _posh_git_job_started_at=0 _posh_git_job_key="" _posh_git_job_git_dir=""
    fi

    # Worker died abnormally (e.g. SIGINT/crash): still run queued follow-up or flush deferred redraw.
    if [[ -z $result_key ]]; then
        if [[ $_posh_git_refresh_pending == true && -n $_posh_git_display_key && $job_key == $_posh_git_display_key ]]; then
            _posh_git_refresh_pending=false
            _posh_git_start_job "$_posh_git_display_key" "${followup_git_dir:-${_posh_git_display_key%:gitdir}}"
        elif [[ $_posh_git_refresh_deferred == true ]]; then
            _posh_git_refresh_deferred=false
            [[ $mode != reap && -o zle ]] && zle reset-prompt
        fi
        return
    fi

    [[ $result_key == $_posh_git_display_key ]] || return

    if [[ $mode == reap ]]; then
        # Synchronous precmd reap: bound completion time so a long foreground
        # command never imposes a bogus debounce on the next refresh.
        (( started_at > _posh_git_last_completed_at )) && _posh_git_last_completed_at=$started_at
        _posh_git_last_completed_key=$result_key
    else
        _posh_git_last_completed_at=${EPOCHREALTIME:-0} _posh_git_last_completed_key=$result_key
    fi
    _posh_git_hint_checked_at=${EPOCHREALTIME:-0}

    if [[ $next_result != $_posh_git_result || $result_key != $_posh_git_result_key ]]; then
        _posh_git_result=$next_result _posh_git_result_key=$result_key
        _posh_git_sync_prompt_var
        [[ $_posh_git_refresh_pending == true ]] && _posh_git_refresh_deferred=true || should_reset=true
    fi

    if [[ $_posh_git_refresh_pending == true ]]; then
        _posh_git_refresh_pending=false
        _posh_git_start_job "$result_key" "${followup_git_dir:-${result_key%:gitdir}}"
    elif [[ $_posh_git_refresh_deferred == true ]]; then
        _posh_git_refresh_deferred=false; should_reset=true
    fi
    $should_reset && [[ $mode != reap && -o zle ]] && zle reset-prompt
}

_posh_git_async_refresh() {
    setopt localoptions noshwordsplit noksharrays noshglob noglobsubst
    local REPLY git_dir next_key; local -a reply; local -F now=${EPOCHREALTIME:-0}
    _posh_git_repo_key || { _posh_git_clear_prompt_state; return; }
    git_dir=$REPLY

    # Separate worktree vs inside-.git keys so `cd .git` never displays a stale branch.
    next_key="$git_dir${${_posh_git_in_gitdir:#false}:+:gitdir}"
    _posh_git_display_key=$next_key
    _posh_git_sync_prompt_var
    [[ $next_key != $_posh_git_result_key ]] && { _posh_git_result=""; POSH_GIT_ASYNC_PROMPT=; }

    if (( _posh_git_fd >= 0 )); then
        if (( $+builtins[zselect] )) && zselect -t 0 -r $_posh_git_fd 2>/dev/null; then
            # Worker already finished or closed pipe: reap without signaling old/reused PID.
            _posh_git_refresh_pending=false
            _posh_git_on_ready $_posh_git_fd reap
        elif (( now > 0 && _posh_git_job_started_at > 0 && now - _posh_git_job_started_at >= POSH_GIT_ASYNC_TIMEOUT_SECONDS )); then
            _posh_git_cancel_job
        elif [[ $_posh_git_job_key == $next_key ]]; then
            _posh_git_refresh_pending=true; return
        else
            _posh_git_cancel_job
        fi
    fi

    __posh_git_detect_status_features
    _posh_git_start_job "$next_key" "$git_dir"
}

autoload -Uz add-zsh-hook
add-zsh-hook precmd _posh_git_async_refresh
add-zsh-hook zshexit _posh_git_cancel_job
