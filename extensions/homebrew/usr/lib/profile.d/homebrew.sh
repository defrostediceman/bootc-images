# shellcheck shell=sh
# Homebrew's tools, after the system's, so none of them stands in for a system command
if [ -x /home/linuxbrew/.linuxbrew/bin/brew ]; then
    export HOMEBREW_PREFIX=/home/linuxbrew/.linuxbrew
    export HOMEBREW_CELLAR=$HOMEBREW_PREFIX/Cellar HOMEBREW_REPOSITORY=$HOMEBREW_PREFIX/Homebrew
    case ":$PATH:" in
        *":$HOMEBREW_PREFIX/bin:"*) ;;
        *) PATH=$PATH:$HOMEBREW_PREFIX/bin:$HOMEBREW_PREFIX/sbin ;;
    esac
    export MANPATH="${MANPATH-}:$HOMEBREW_PREFIX/share/man" INFOPATH="${INFOPATH:+$INFOPATH:}$HOMEBREW_PREFIX/share/info"
fi
