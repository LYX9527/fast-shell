//! Fixed startup for a user-confirmed Bash session. No PTY input, shell snippets from
//! callers, or startup-file changes. The token correlates a prompt to this startup;
//! it is not proof that an SSH server or its programs are trustworthy.

#[derive(Debug)]
pub(crate) struct BashStartup(String);

impl BashStartup {
    pub(crate) fn new(token: String) -> Option<Self> {
        (token.len() == 32
            && token
                .bytes()
                .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
        .then_some(Self(token))
    }

    pub(crate) fn command(&self) -> String {
        // An interactive Bash using --rcfile does not use Bash's native login mode.
        // Source the same login profiles in the interactive shell, not in a wrapper
        // whose unexported functions, aliases, and PROMPT_COMMAND would be lost.
        // Close our descriptor before executing any of the account's profile code.
        format!(
            "{}{}{}",
            r#"exec /bin/bash --noprofile --rcfile /dev/fd/9 -i 9<<'__FASTSHELL_STARTUP__'
{
exec 9<&-
if [[ -r /etc/profile ]]; then builtin source /etc/profile; fi
for __fs_login_profile in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
    if [[ -r $__fs_login_profile && -f $__fs_login_profile ]]; then
        builtin source "$__fs_login_profile"
        break
    fi
done
unset __fs_login_profile
__fs_v2_writable() {
    local spec flags
    spec=$(builtin declare -p "$1" 2>/dev/null) || return 0
    flags=${spec#declare -}
    flags=${flags%% *}
    [[ $flags != *r* && $flags != *n* ]]
}
if [[ $- == *i* && $- != *x* && $- != *v* ]] && builtin shopt -q promptvars && builtin shopt -qo emacs && ! builtin shopt -qo posix && __fs_v2_writable PS1 && __fs_v2_writable PROMPT_COMMAND; then
    __fs_v2_token='"#,
            self.0,
            r#"'
    __fs_v2_seq=0
    __fs_v2_status=0
    __fs_v2_suffix='\[\e]777;FastShell;${__fs_v2_token};${__fs_v2_seq};${__fs_v2_status}\a\]'
    __fs_v2_first() {
        local previous=$?
        __fs_v2_status=$previous
        __fs_v2_seq=$((__fs_v2_seq + 1))
        return "$previous"
    }
    __fs_v2_last() {
        local previous=$?
        if builtin shopt -q promptvars && builtin shopt -qo emacs && ! builtin shopt -qo posix; then
            case $PS1 in
                *"$__fs_v2_suffix") ;;
                *) PS1+="$__fs_v2_suffix" ;;
            esac
        else
            PS1=${PS1%"$__fs_v2_suffix"}
        fi
        return "$previous"
    }
    if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) && [[ $(builtin declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a '* ]]; then
        PROMPT_COMMAND=(__fs_v2_first "${PROMPT_COMMAND[@]}" __fs_v2_last)
    else
        PROMPT_COMMAND=__fs_v2_first$'\n'"${PROMPT_COMMAND-}"$'\n'__fs_v2_last
    fi
fi
builtin unset -f __fs_v2_writable
}
__FASTSHELL_STARTUP__
"#
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn startup_only_accepts_opaque_token() {
        assert!(BashStartup::new("x".repeat(32)).is_none());
        assert!(BashStartup::new("0".repeat(31)).is_none());
        assert!(BashStartup::new(format!("{}'", "0".repeat(31))).is_none());
        let startup = BashStartup::new("a".repeat(32)).unwrap();
        let command = startup.command();
        assert!(command.starts_with("exec /bin/bash --noprofile --rcfile /dev/fd/9 -i 9<<"));
        assert_eq!(command.matches(&startup.0).count(), 1);
    }
}
