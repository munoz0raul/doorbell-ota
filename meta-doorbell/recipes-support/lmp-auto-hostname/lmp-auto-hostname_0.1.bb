# Automatic hostname update based on hardware-specific information.
#
# Vendored from meta-lmp so the IMAGE_INSTALL:append in kas/common.yml always
# resolves without depending on meta-lmp being pulled by the Foundries base.
# Default "serial" mode names each board <machine>-<SoC serial>, so every
# doorbell is uniquely addressable and rollouts can target it by name prefix.
SUMMARY = "Automatic hostname update based on hardware specific information"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://lmp-auto-hostname.service.in \
    file://lmp-update-hostname.sh \
"

inherit allarch systemd

RDEPENDS:${PN} = "systemd"

PACKAGE_ARCH = "${MACHINE_ARCH}"
SYSTEMD_SERVICE:${PN} = "lmp-auto-hostname.service"
SYSTEMD_AUTO_ENABLE:${PN} = "enable"

# Build-time customization (see lmp-update-hostname.sh for semantics).
LMP_HOSTNAME_MACHINE ?= "${MACHINE}"
LMP_HOSTNAME_MODE ?= "serial"
LMP_HOSTNAME_NETDEVICE ?= ""
LMP_HOSTNAME_FIOVB_VAR ?= ""

do_compile() {
    sed -e 's|@@LMP_HOSTNAME_MACHINE@@|${LMP_HOSTNAME_MACHINE}|g' \
        -e 's|@@LMP_HOSTNAME_MODE@@|${LMP_HOSTNAME_MODE}|g' \
        -e 's|@@LMP_HOSTNAME_NETDEVICE@@|${LMP_HOSTNAME_NETDEVICE}|g' \
        -e 's|@@LMP_HOSTNAME_FIOVB_VAR@@|${LMP_HOSTNAME_FIOVB_VAR}|g' \
        ${UNPACKDIR}/lmp-auto-hostname.service.in > ${B}/lmp-auto-hostname.service
}

do_install() {
    install -d ${D}${bindir}
    install -m 0755 ${UNPACKDIR}/lmp-update-hostname.sh ${D}${bindir}/lmp-update-hostname

    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${B}/lmp-auto-hostname.service ${D}${systemd_system_unitdir}
}
