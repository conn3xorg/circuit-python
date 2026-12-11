# Facts give each host's distribution, which picks the package name.
data "conn3x_host" "facts" {
  for_each = var.hosts

  ssh {
    host             = try(each.value.address, each.value)
    host_key         = try(each.value.host_key, null)
    user             = try(each.value.user, var.ssh_user)
    port             = try(each.value.port, var.ssh_port)
    private_key_file = try(each.value.private_key_file, var.ssh_private_key_file)
    jump_hosts       = try(each.value.jump_hosts, null)
    known_hosts_file = var.ssh_known_hosts_file
  }

  lifecycle {
    # The branches below know only Debian and Red Hat, so stop the rest here.
    postcondition {
      condition     = contains(["debian", "redhat"], self.os_family)
      error_message = "Host ${each.key} runs ${self.os_id}, from the ${self.os_family} family. This circuit supports the Debian and Red Hat families."
    }
  }
}

locals {
  # Succeeds when only root can change a path: every part of it as written,
  # each link on the way one step at a time, and everything in it. Add the
  # path after this.
  root_only = trimspace(<<-EOT
    only_root_changes() {
      case $1 in /*) ;; *) return 1 ;; esac
      [ "$${2:-0}" -lt 40 ] || return 1
      # The /. keeps a trailing slash from hiding a link from -L.
      p=$1/.
      while :; do
        if [ -L "$p" ]; then
          [ "$(stat -c %u -- "$p")" = 0 ] || return 1
          t=$(readlink -- "$p")
          case $t in /*) ;; *) t=$(dirname -- "$p")/$t ;; esac
          (only_root_changes "$t" $(($${2:-0} + 1))) || return 1
        elif [ -e "$p" ]; then
          [ "$(stat -c %u -- "$p")" = 0 ] && [ $((0$(stat -c %a -- "$p") & 022)) = 0 ] || return 1
        fi
        [ "$p" != / ] || return 0
        p=$(dirname -- "$p")
      done
    }
    root_only() {
      (only_root_changes "$1") || { echo "$1 can be changed by an account other than root, so root won't run what's under it" >&2; return 1; }
      [ -z "$(find "$(readlink -m -- "$1")" \( ! -uid 0 -o \( -perm /022 ! -type l \) \) -print -quit 2>/dev/null)" ] || { echo "$1 can be changed by an account other than root, so root won't run what's in it" >&2; return 1; }
    }
    root_only
  EOT
  )

  venv_packages = merge([for venv, packages in var.venvs : {
    for name, version in packages : "${venv} ${name}" => { venv = venv, name = name, version = version }
  }]...)
}

circuit "python" {
  hosts = var.hosts

  ssh {
    user             = var.ssh_user
    port             = var.ssh_port
    private_key_file = var.ssh_private_key_file
    known_hosts_file = var.ssh_known_hosts_file
    become           = var.ssh_become
  }

  step "package" {
    package {
      name = "python3"
    }
  }

  # Debian and Ubuntu split venv and pip's bundled wheel out of python3. The
  # Red Hat family ships them with it.
  step "venv_support" {
    package {
      name = data.conn3x_host.facts[each.key].os_family == "debian" ? "python3-venv" : "python3"
    }
  }

  # The check runs pip, not just looks for it, so a venv left behind by a
  # distribution upgrade to a new Python minor release gets rebuilt. Root only
  # runs what's in a venv if no other account can change it or the way to it.
  step "venv" {
    for_each = var.venvs
    command {
      command = "${local.root_only} '${item.key}' || exit 1; /usr/bin/python3 -m venv '${item.key}'"
      unless  = "${local.root_only} '${item.key}' 2>/dev/null && '${item.key}/bin/python' -m pip --version >/dev/null 2>&1"
    }
  }

  step "venv_package" {
    for_each = local.venv_packages
    command {
      command = "${local.root_only} '${item.value.venv}' || exit 1; '${item.value.venv}/bin/python' -m pip install --quiet --disable-pip-version-check '${item.value.name}==${item.value.version}'"
      unless  = "${local.root_only} '${item.value.venv}' 2>/dev/null && '${item.value.venv}/bin/python' -c 'import importlib.metadata as m, sys; sys.exit(m.version(sys.argv[1]) != sys.argv[2])' '${item.value.name}' '${item.value.version}' 2>/dev/null"
    }
  }
}
