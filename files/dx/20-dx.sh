#!/usr/bin/env bash
# dx privileged-setup hook -- verbatim from the upstream dx overlay
# (system_files_overrides/dx/usr/share/ublue-os/privileged-setup.hooks.d/20-dx.sh,
# identical in ublue-os/bluefin-lts and projectbluefin/bluefin-lts). The
# projectbluefin bases drop it together with the -dx images; we replicate the
# dx overlay (build_files/dx.sh), so we ship the hook too: it creates the
# docker group and adds wheel users to it on first boot of a deployment.

source /usr/lib/ublue/setup-services/libsetup.sh

version-script dx-usergroups-lts privileged 1 || exit 0

# Function to append a group entry to /etc/group
append_group() {
	local group_name="$1"
	if ! grep -q "^$group_name:" /etc/group; then
		echo "Appending $group_name to /etc/group"
		grep "^$group_name:" /usr/lib/group | tee -a /etc/group >/dev/null
	fi
}

# Setup Groups
append_group docker

mapfile -t wheelarray < <(getent group wheel | cut -d ":" -f 4 | tr ',' '\n')
for user in "${wheelarray[@]}"; do
	usermod -aG docker "$user"
done
