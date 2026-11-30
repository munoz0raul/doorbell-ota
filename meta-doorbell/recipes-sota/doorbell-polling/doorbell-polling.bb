SUMMARY = "Fast aktualizr-lite polling for the doorbell demo (5s)"
DESCRIPTION = "Drops an aktualizr-lite conf.d fragment that lowers the update \
check interval from the 300s default to 5s, so rollouts reach the device almost \
immediately. Purely a demo convenience; raise it for production fleets."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://90-doorbell-polling.toml"

# Install the local file from ${UNPACKDIR} (= ${WORKDIR}/sources). Scarthgap-era
# OE split SRC_URI unpacking out of ${WORKDIR} into ${UNPACKDIR}; referencing
# ${WORKDIR} here fails with "cannot stat .../90-doorbell-polling.toml".
do_install() {
    install -d ${D}${sysconfdir}/sota/conf.d
    install -m 0644 ${UNPACKDIR}/90-doorbell-polling.toml \
        ${D}${sysconfdir}/sota/conf.d/90-doorbell-polling.toml
}

FILES:${PN} = "${sysconfdir}/sota/conf.d/90-doorbell-polling.toml"
