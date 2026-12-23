#!/usr/bin/env bash
# Yes and no answers, for install.sh and uninstall.sh.

# yes_no <text>: prints true or false, fails for anything else.
yes_no() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    y | yes | true) echo true ;;
    n | no | false) echo false ;;
    *) return 1 ;;
  esac
}

# ask_yes_no <question> <default y or n>: prints true or false, and asks until the answer is one.
ask_yes_no() {
  local answer
  while :; do
    read -r -p "$1 (y/n) [$2]: " answer || { echo "Error: no answer to \"$1\"" >&2; return 1; }
    yes_no "${answer:-$2}" && return
    echo "Please answer yes or no." >&2
  done
}

# yes_no_variable <name>: turns a variable that is set into true or false, or stops.
yes_no_variable() {
  local value
  [ -n "${!1:-}" ] || return 0
  value="$(yes_no "${!1}")" || { echo "Error: $1=${!1} is not valid. Use true or false. Nothing was changed."; exit 1; }
  printf -v "$1" '%s' "$value"
}
