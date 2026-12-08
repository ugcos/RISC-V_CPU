################################################################################
#
# riscvcpu-mmutest
#
################################################################################

RISCVCPU_MMUTEST_SITE = $(BR2_EXTERNAL_RISCVCPU_PATH)/package/riscvcpu-mmutest/src
RISCVCPU_MMUTEST_SITE_METHOD = local

define RISCVCPU_MMUTEST_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) -fPIC -shared -o $(@D)/libmmut.so $(@D)/libmmut.c
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -o $(@D)/mmutest $(@D)/mmutest.c -L$(@D) -lmmut
endef

define RISCVCPU_MMUTEST_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/libmmut.so $(TARGET_DIR)/usr/lib/libmmut.so
	$(INSTALL) -D -m 0755 $(@D)/mmutest $(TARGET_DIR)/usr/bin/mmutest
endef

$(eval $(generic-package))
