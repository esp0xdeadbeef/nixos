{ config
, lib
, name ? null
, pkgs
, self ? null
, ...
}:
let
  cfg = config.local.shell.zshPrompt;
  hostName = config.networking.hostName or "unknown";
  defaultUser = config.local.users.primary.resolvedName;
  hostMap =
    if self == null then
      { }
    else
      self.lib.hosts or { };
  hostPath =
    if name != null && builtins.hasAttr name hostMap then
      hostMap.${name}
    else
      null;
  isServer = hostPath != null && lib.hasPrefix "nixos/server/" hostPath;

  # oh-my-zsh's compinit is the single largest fixed cost of an interactive
  # shell (~0.5 s cold vs ~35 ms warm).  Two things must be true for it to stay
  # warm:
  #
  #   1. compinit must run ONCE.  NixOS defaults `enableGlobalCompInit` to true,
  #      which emits a bare `compinit` into /etc/zshrc that writes
  #      `$HOME/.zcompdump`; oh-my-zsh then runs compinit again with its own
  #      dump path.  Both were cold on every shell and each paid the full cost.
  #      oh-my-zsh owns compinit here, so the global one is disabled.
  #   2. The dump must survive a reboot.  These hosts boot from a tmpfs root, so
  #      most of $HOME is discarded.  The cache lives at the per-user
  #      `$HOME/.cache/oh-my-zsh`, which the impermanence profile bind-mounts
  #      from the persistent home.
  #
  # The cache is per-user rather than a shared /persist/var/cache directory:
  # oh-my-zsh adds `$ZSH_CACHE_DIR/completions` to fpath, and zsh's compaudit
  # rejects a group-writable cache parent, while making it root-owned read-only
  # breaks `rm -f "$ZSH_COMPDUMP"` for normal users.  Keeping each user's cache
  # in their own persisted home avoids both failure modes.
  #
  # The dump path is fixed (not host/version templated) because a single
  # persistent path can only back one dump; omz validates the content anyway
  # (it appends its revision + fpath and rebuilds when they change).

  role =
    if isServer then
      "server"
    else if lib.hasPrefix "l-" hostName then
      "laptop"
    else if lib.hasPrefix "s-router-" hostName then
      "router-vm"
    else if hostName == "s-agents" then
      "agents-vm"
    else if lib.hasPrefix "s-" hostName then
      "shell-vm"
    else
      "host";

  color =
    if isServer then
      "red"
    else if hostName == "l-envil" then
      "green"
    else if hostName == "l-esp" then
      "yellow"
    else if hostName == "l-portal" then
      "cyan"
    else if hostName == "s-agents" then
      "magenta"
    else if lib.hasPrefix "s-router-" hostName then
      "cyan"
    else if lib.hasPrefix "s-" hostName then
      "blue"
    else
      "white";
in
{
  options.local.shell.zshPrompt = {
    enable = lib.mkEnableOption "deterministic zsh prompt";
  };

  config = lib.mkIf cfg.enable {
    environment = {
      systemPackages = with pkgs; [
        fzf
      ];

      variables = {
        EDITOR = "vim";
        VISUAL = "vim";
        HISTSIZE = "100000000";
      };
    };

    users.defaultUserShell = lib.mkOverride 900 pkgs.zsh;

    programs.zsh = {
      enable = true;

      # oh-my-zsh below runs compinit itself; the NixOS-generated one in
      # /etc/zshrc would duplicate it (see the compinit note in this module).
      enableGlobalCompInit = lib.mkDefault false;

      shellInit = lib.mkBefore ''
        if [[ -n "$HOME" && "$HOME" != "/" && ! -e "$HOME/.zshrc" ]]; then
          touch -- "$HOME/.zshrc" 2>/dev/null || true
        fi
      '';

      ohMyZsh = {
        enable = true;
        preLoaded = lib.mkBefore ''
          zstyle ':omz:update' mode disabled
          DISABLE_AUTO_UPDATE=true
          DISABLE_UPDATE_PROMPT=true

          # Keep the compinit dump and omz cache per-user in the home cache
          # directory, which impermanence persists (see the compinit note in
          # this module).  Both variables are read by $ZSH/oh-my-zsh.sh, which
          # is sourced after this block.
          ZSH_CACHE_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/oh-my-zsh"
          ZSH_COMPDUMP="''${ZSH_CACHE_DIR}/.zcompdump"
          if [[ ! -d "$ZSH_CACHE_DIR" ]]; then
            mkdir -p -- "$ZSH_CACHE_DIR" 2>/dev/null || true
          fi
        '';
        plugins = [
          "fzf"
          "sudo"
          "systemadmin"
        ];
        theme = lib.mkForce "";
      };

      interactiveShellInit = lib.mkAfter ''
                setopt prompt_subst
                setopt hist_ignore_all_dups
                setopt share_history
                autoload -Uz colors && colors

                export HISTSIZE=1000000000
                export SAVEHIST=1000000000
                export EDITOR="''${EDITOR:-vim}"
                export VISUAL="''${VISUAL:-vim}"
                if [[ -d "/persist/$HOME" ]]; then
                  export HISTFILE="/persist/$HOME/.zsh_history"
                elif [[ -z "$HISTFILE" ]]; then
                  export HISTFILE="$HOME/.zsh_history"
                fi
                if [[ -n "$HISTFILE" ]]; then
                  mkdir -p -- "''${HISTFILE:h}" 2>/dev/null || true
                  touch -- "$HISTFILE" 2>/dev/null || true
                fi

                if [[ -r "$HOME/.aliases" ]]; then
                  source "$HOME/.aliases"
                fi

                if [[ -x "${pkgs.fzf}/bin/fzf" ]]; then
                  source <(${pkgs.fzf}/bin/fzf --zsh)
                fi

                if [[ -n "$SSH_CONNECTION" ]]; then
                  typeset __prompt_host_prefix="%F{244}ssh:%F{${color}}"
                else
                  typeset __prompt_host_prefix="%F{${color}}"
                fi

                if [[ "$USER" == "root" ]]; then
                  typeset __prompt_user_color="red"
                elif [[ "$USER" == "${defaultUser}" ]]; then
                  typeset __prompt_user_color="green"
                else
                  typeset __prompt_user_color="blue"
                fi

                __prompt_git_main_state() {
                  local git_dir branch upstream head upstream_head symbol color label
                  local -a git_timeout

                  git_timeout=("${pkgs.coreutils}/bin/timeout" "0.3")
                  git_cmd="${pkgs.git}/bin/git"
                  git_dir="$("''${git_timeout[@]}" "$git_cmd" rev-parse --git-dir 2>/dev/null)" || return 0
                  [[ -n "$git_dir" ]] || return 0

                  branch="$("''${git_timeout[@]}" "$git_cmd" symbolic-ref --quiet --short HEAD 2>/dev/null || "''${git_timeout[@]}" "$git_cmd" rev-parse --short HEAD 2>/dev/null)" || branch="detached"
                  upstream="$("''${git_timeout[@]}" "$git_cmd" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" || upstream=""
                  head="$("''${git_timeout[@]}" "$git_cmd" rev-parse --verify HEAD 2>/dev/null)" || return 0
                  upstream_head="$(
                    if [[ -n "$upstream" ]]; then
                      "''${git_timeout[@]}" "$git_cmd" rev-parse --verify "$upstream" 2>/dev/null
                    fi
                  )"

                  if [[ -z "$upstream" ]]; then
                    symbol="✗"
                    color="red"
                    label="no-upstream"
                  elif ! "''${git_timeout[@]}" "$git_cmd" diff --quiet --ignore-submodules -- 2>/dev/null || ! "''${git_timeout[@]}" "$git_cmd" diff --cached --quiet --ignore-submodules -- 2>/dev/null; then
                    symbol="✗"
                    color="red"
                    label="dirty"
                  elif [[ -z "$upstream_head" || "$head" != "$upstream_head" ]]; then
                    symbol="✗"
                    color="red"
                    label="$upstream"
                  else
                    symbol="✓"
                    color="green"
                    label=""
                  fi

                  if [[ -n "$label" ]]; then
                    printf ' %%F{244}- %%F{${color}}[%%F{244}%s%%F{${color}}] [%%F{%s}%s%%F{244} %s%%F{${color}}]%%f' "$branch" "$color" "$symbol" "$label"
                  else
                    printf ' %%F{244}- %%F{${color}}[%%F{244}%s%%F{${color}}] [%%F{%s}%s%%F{${color}}]%%f' "$branch" "$color" "$symbol"
                  fi
                }

                PROMPT='%F{${color}}┌─[%B%F{$__prompt_user_color}%n%F{244}@''${__prompt_host_prefix}${hostName}%b%F{${color}}:%F{244}${role}%F{${color}}]%F{244} - %F{${color}}[%F{244}%~%F{${color}}]$(__prompt_git_main_state)%F{244} - %F{${color}}[%F{244}%D{%Y-%m-%d %H:%M}%F{${color}}]%f
        %F{${color}}└─[%(?.%F{green}.%F{red})%#%F{${color}}]%f '
                RPROMPT=""
      '';
    };
  };
}
