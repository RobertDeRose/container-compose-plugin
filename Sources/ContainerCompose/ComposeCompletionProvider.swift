// Copyright © 2026 Robert DeRose and the container-compose-plugin contributors.
// SPDX-License-Identifier: Apache-2.0

import ArgumentParser

enum ComposeCompletionShell: String, CaseIterable, ExpressibleByArgument, Sendable {
    case bash
    case zsh
    case fish
}

/// Provides static shell completions without starting the guest.
///
/// Refresh the suggestions when updating the pinned Compose CLI.
enum ComposeCompletionProvider {
    static func script(for shell: ComposeCompletionShell) -> String {
        switch shell {
        case .bash:
            return bash
        case .zsh:
            return zsh
        case .fish:
            return fish
        }
    }

    static let commands =
        "alpha attach bridge build commit config convert cp create down events exec export images kill logs ls pause port ps publish pull push restart rm run scale start stats stop top unpause up version volumes wait watch"
    static let composeOptions =
        "--all-resources --ansi --compatibility --dry-run --env-file --file --parallel --profile --progress --project-directory --project-name"
    static let pluginOptions = "--install-path --socket-path --completions"

    private static let bash = """
        # container compose completion (static suggestions for the guest CLI)
        if [[ "${_container_compose_installed:-0}" != 1 ]]; then
            _container_compose_previous_spec="$(complete -p container 2>/dev/null)" || true
            _container_compose_previous_completion=""
            if [[ "$_container_compose_previous_spec" =~ -F[[:space:]]+([^[:space:]]+) ]]; then
                _container_compose_previous_completion="${BASH_REMATCH[1]}"
            fi
        fi
        _container_compose_complete() {
            local cur="${COMP_WORDS[COMP_CWORD]}"
            if [[ "${COMP_WORDS[1]}" != "compose" ]]; then
                if [[ -n "$_container_compose_previous_completion" ]]; then
                    "$_container_compose_previous_completion" "$@"
                fi
                return
            fi
            if (( COMP_CWORD <= 2 )); then
                COMPREPLY=( $(compgen -W "\(pluginOptions) \(composeOptions) \(commands)" -- "$cur") )
            else
                COMPREPLY=( $(compgen -W "\(composeOptions) \(commands)" -- "$cur") )
            fi
        }
        if [[ -n "$_container_compose_previous_completion" ]]; then
            eval "${_container_compose_previous_spec/-F $_container_compose_previous_completion/-F _container_compose_complete}"
        else
            complete -o bashdefault -o default -F _container_compose_complete container
        fi
        _container_compose_installed=1
        """

    private static let zsh = """
        # container compose completion (static suggestions for the guest CLI)
        if (( ! ${+_container_compose_previous_completion} )); then
            typeset -g _container_compose_previous_completion="${_comps[container]-}"
        fi
        _container_compose() {
            if [[ "$words[2]" != compose ]]; then
                if [[ -n "$_container_compose_previous_completion" ]]; then
                    "$_container_compose_previous_completion" "$@"
                    return
                fi
                return 1
            fi
            if (( CURRENT == 3 )); then
                compadd -- \(pluginOptions) \(composeOptions) \(commands)
            else
                compadd -- \(composeOptions) \(commands)
            fi
        }
        compdef _container_compose container
        """

    private static let fish = """
        # container compose completion (static suggestions for the guest CLI)
        complete -c container -n 'test (count (commandline -opc)) -eq 2; and test (commandline -opc)[2] = compose' -a '\(pluginOptions) \(composeOptions) \(commands)'
        complete -c container -n 'test (count (commandline -opc)) -gt 2; and test (commandline -opc)[2] = compose' -a '\(composeOptions) \(commands)'
        """
}
