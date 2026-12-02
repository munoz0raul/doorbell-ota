SUMMARY = "Zero-touch first-boot registration with your self-hosted update-server"
DESCRIPTION = "Installs a first-boot systemd oneshot that registers this device \
with your update-server using a baked, revocable API token (the self-hosted \
server's token-authorized POST /v1/devices needs no human approval). The token \
and real server address are SENTINELS in the committed tree and are injected at \
build time via the gitignored kas/site.yml overlay, so nothing secret enters \
git and the public image stays inert (falls back to manual fio-enroll.sh). \
See docs/04."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://doorbell-auto-register.sh \
    file://doorbell-auto-register.service \
"

inherit systemd

# The baked env file embeds ${MACHINE}, so this package is machine-specific.
PACKAGE_ARCH = "${MACHINE_ARCH}"

SYSTEMD_SERVICE:${PN} = "doorbell-auto-register.service"
SYSTEMD_AUTO_ENABLE:${PN} = "enable"

# fio-device-register comes from the Foundries SOTA base (same tool fio-enroll.sh
# uses). We don't hard-RDEPEND on it so a layout/rename can't break do_rootfs;
# the script degrades gracefully and logs if the tool is ever absent.

# Provisioning inputs. ALL default to empty / sentinel so the COMMITTED repo
# builds an image that does NOT auto-register. kas/common.yml sets the sentinels;
# the gitignored kas/site.yml overlay re-assigns the real values on the box.
DOORBELL_REG_TOKEN ?= ""
FIO_DEVICE_API ?= "http://demo-server.local:8080/v1/devices"
LMP_FACTORY_TAG ?= "main"
FIO_DNSNAME ?= "demo-server.local"

do_install() {
    install -d ${D}${bindir}
    install -m 0755 ${UNPACKDIR}/doorbell-auto-register.sh ${D}${bindir}/doorbell-auto-register

    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${UNPACKDIR}/doorbell-auto-register.service ${D}${systemd_system_unitdir}

    # Provisioning env file — carries the SHARED registration token. 0600 root.
    # An empty API_TOKEN (the committed default) keeps the first-boot service inert.
    install -d -m 0700 ${D}${sysconfdir}/doorbell
    cat > ${D}${sysconfdir}/doorbell/auto-register.env <<EOF
# Baked at build time from kas/site.yml (gitignored). Empty API_TOKEN or the
# demo-server.local sentinel => the first-boot service stays inert and this
# device waits for a manual fio-enroll.sh (docs/04).
DEVICE_API="${FIO_DEVICE_API}"
API_TOKEN="${DOORBELL_REG_TOKEN}"
TAG="${LMP_FACTORY_TAG}"
HWID="${MACHINE}"
DNSNAME="${FIO_DNSNAME}"
EOF
    chmod 0600 ${D}${sysconfdir}/doorbell/auto-register.env
}

FILES:${PN} = "${bindir}/doorbell-auto-register \
    ${systemd_system_unitdir}/doorbell-auto-register.service \
    ${sysconfdir}/doorbell/auto-register.env \
"

# The baked token is part of this task's output — make the signature depend on it
# so a changed token forces a rebuild instead of silently reusing stale sstate.
do_install[vardeps] += "DOORBELL_REG_TOKEN FIO_DEVICE_API LMP_FACTORY_TAG FIO_DNSNAME"
