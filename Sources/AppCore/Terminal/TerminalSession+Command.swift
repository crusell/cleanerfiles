import VFS

extension TerminalSession {
    /// What the server runs in place of the login shell: the same shell, in the folder. If it cannot go there, the shell
    /// says so and starts where a login does. nil for a folder with a control character in its name, which is not handed
    /// to a shell (security.md section 4.2), and for one on Windows, whose shell has no `exec`.
    ///
    /// `sh` is asked for because the login shell can be one that reads `cd` and `$SHELL` in another way. bash also gets
    /// `bashStart` in its environment, with the number of its process.
    static func command(in folder: VFSPath) -> [UInt8]? {
        guard let path = shellPath(of: folder) else { return nil }
        let (first, second) = bashStart(in: path)
        let script =
            Array("cd ".utf8) + quoted(path, special: "'") + Array("; case $SHELL in */bash) PROMPT_COMMAND=".utf8)
            + quoted(first, special: "'") + Array(#""$$${PROMPT_COMMAND:+x}""#.utf8) + quoted(second, special: "'")
            + Array(#""${PROMPT_COMMAND:+; $PROMPT_COMMAND}"; export PROMPT_COMMAND;; esac; "#.utf8)
            + Array(#"exec "${SHELL:-sh}" -l"#.utf8)
        // `\` is special between the quotes of fish, and `!` between those of tcsh. The csh of BSD takes only words of
        // less than 1,024 bytes, so `sh` gets the script in parts.
        return parts(of: script).reduce(Array(#"exec sh -c 'IFS=; eval "$*"' sh"#.utf8)) {
            $0 + [UInt8(ascii: " ")] + quoted($1, special: #"'\!"#)
        }
    }

    /// None is long, also in quotes, and none begins within a character.
    private static func parts(of script: [UInt8]) -> [[UInt8]] {
        let special = Array(#"'\!"#.utf8)
        var parts: [[UInt8]] = [[]]
        var length = 0
        for byte in script {
            if length > 800, byte & 0xC0 != 0x80 {
                parts.append([])
                length = 0
            }
            parts[parts.count - 1].append(byte)
            length += special.contains(byte) ? 4 : 1
        }
        return parts
    }

    /// What bash runs once, before its first prompt and so after its login files, without the number of the process
    /// between the two parts. It goes to the folder, because a login file can have left it, and lets the prompt report
    /// itself (OSC 133), unless it does already. bash before 4.4 cannot report commands.
    ///
    /// A login file that sets PROMPT_COMMAND anew takes this away, and then bash starts as it would without it, except that
    /// the new value stays in the environment. One that adds to it keeps what it added, which finds the
    /// exit status of the last command, unless it stands in one command with this. One that the server itself has in
    /// the environment comes after this, and the number then has an `x`. Another bash that a login file starts only
    /// forgets all this. `__cfm_prompt` stays in PROMPT_COMMAND only if something else there can set PS1 anew, no
    /// DEBUG trap would hear of it, and it does not go on to other shells in the environment.
    ///
    /// On one line, because tcsh takes no end of a line between quotes.
    private static func bashStart(in path: [UInt8]) -> (first: [UInt8], second: [UInt8]) {
        let functions = #"""
            : cfm-begin; if ! declare -F __cfm_prompt >/dev/null; then
            __cfm_version=$((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]));
            __cfm_prompt() {
            if [[ ${PS1-} != *'133;A'* ]]; then
            PS1='\[\e]133;D\a\e]133;A\a\]'${PS1-};
            if [[ ${PS0-} != *'133;C'* ]] && ((__cfm_version >= 404)); then PS0='\e]133;C\a'${PS0-}; fi;
            fi; };
            __cfm_start() {
            local flags; flags=$(declare -p PROMPT_COMMAND); flags=${flags%% PROMPT_*}; flags=${flags#declare -};
            if [[ $flags != *r* ]]; then
            export -n PROMPT_COMMAND;
            if [[ $PROMPT_COMMAND == *': cfm-begin;'* ]]; then
            local before=${PROMPT_COMMAND%%': cfm-begin;'*} rest=${PROMPT_COMMAND##*': cfm-end'};
            while [[ $before == *[$' \t'] ]]; do before=${before%?}; done;
            while [[ $rest == [$' \t']* ]]; do rest=${rest#?}; done;
            if [[ ( -z $before || $before == *[$'\n;'] ) && ( -z $rest || $rest == [$'\n;']* ) ]]; then
            while [[ $rest == [$' \t\n;']* ]]; do rest=${rest#?}; done;
            PROMPT_COMMAND=$before$rest;
            else PROMPT_COMMAND="$before : $rest"; fi;
            fi;
            if [[ $1 == *x ]]; then export PROMPT_COMMAND;
            elif [[ -z $PROMPT_COMMAND && $flags != *a* ]]; then unset PROMPT_COMMAND; fi;
            fi;
            if [[ $$ != "${1%x}" ]]; then unset -f __cfm_prompt; unset __cfm_version; return; fi;
            builtin cd -- "$2" 2>/dev/null;
            if [[ $flags != *r* && $1 != *x && -n ${PROMPT_COMMAND[*]-} && -z $3 ]]; then
            if [[ $flags == *a* ]] && ((__cfm_version >= 501)); then PROMPT_COMMAND+=(__cfm_prompt);
            else PROMPT_COMMAND+=$'\n'__cfm_prompt; fi;
            fi;
            __cfm_prompt; };
            __cfm_start 
            """#
        let end = #" "$(trap -p DEBUG)"; unset -f __cfm_start; fi; : cfm-end"#
        return (
            Array(functions.replacing("\n", with: " ").utf8),
            [UInt8(ascii: " ")] + quoted(path, special: "'") + Array(end.utf8)
        )
    }

    static func shellPath(of folder: VFSPath) -> [UInt8]? {
        let path = folder.components.flatMap { [UInt8(ascii: "/")] + $0.raw }
        guard !path.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
        // Windows, where the first folder is a drive.
        if let drive = folder.components.first?.raw, drive.count == 2, drive.last == UInt8(ascii: ":") { return nil }
        return path.isEmpty ? [UInt8(ascii: "/")] : path
    }

    /// Between single quotes, and each special byte outside them with a backslash.
    static func quoted(_ bytes: [UInt8], special: String) -> [UInt8] {
        let special = Array(special.utf8)
        let quote = UInt8(ascii: "'")
        return [quote]
            + bytes.flatMap { special.contains($0) ? [quote, UInt8(ascii: #"\"#), $0, quote] : [$0] } + [quote]
    }
}
