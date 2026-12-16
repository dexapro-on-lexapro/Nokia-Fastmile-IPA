// SPDX-License-Identifier: GPL-2.0
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef uint32_t u32;
static u32 bank[0x2000 / 4];
static unsigned long jiffies;
static int votes, until_stop;

#define __init
#define __exit
#define __iomem
#define HZ 100
#define module_param(...)
#define MODULE_PARM_DESC(...)
#define MODULE_LICENSE(...)
#define MODULE_DESCRIPTION(...)
#define module_init(...)
#define module_exit(...)
#define pr_info(...)
#define pr_warn(...)
#define pr_err(...)
#define dsb(x)
#define READ_ONCE(x) (x)
#define time_after(a,b) ((a) > (b))
#define ioremap(pa, size) bank
#define iounmap(p)
#define readl_relaxed(p) (assert(votes == 1), *(u32 *)(p))
#define writel_relaxed(v, p) (assert(votes == 1), *(u32 *)(p) = (v))
#define kthread_run(...) ((struct task_struct *)1)
#define kthread_stop(t)
#define kthread_should_stop() (until_stop-- <= 0)
#define msleep_interruptible(ms)
#define IS_ERR(t) false
#define PTR_ERR(t) (-1)
#include "module.inc"

void ipa3_inc_client_enable_clks(struct aod_ipa_client_log *id) { votes++; }
void ipa3_dec_client_disable_clks(struct aod_ipa_client_log *id) { votes--; }

#define EP(reg) bank[((reg) + 8 * EP_STRIDE) / 4]
static void reset(void)
{
	assert(!votes);
	memset(bank, 0, sizeof(bank));
	ipa_reg_pa = 0x3f40000;
	jiffies = 0;
	mux_id = 2;
	confirm = reverted = false;
	EP(REG_HDR) = 14;
	EP(REG_NAT) = 1;
	EP(REG_SEQ) = SEQ_EOGRE;
	EP(REG_UCP_CFG) = UCP_EOGRE;
	EP(REG_HDR_META) = 0xabff1234;
}

static void tick(void)
{
	until_stop = 2;
	aod_ipaseq_fn(NULL);
	assert(!votes);
}

int main(void)
{
	reset();
	EP(REG_HDR) = 18;
	assert(aod_ipaseq_init() == -ENODEV);
	EP(REG_HDR) = 14;
	EP(REG_NAT) = 0;
	assert(aod_ipaseq_init() == -ENODEV);
	assert(!applied && EP(REG_HDR_META) == 0xabff1234);
	reset();
	assert(!aod_ipaseq_init());
	assert(EP(REG_HDR_META) == 0xab021234 && EP(REG_SEQ) == 4 && !EP(REG_UCP_CFG));
	jiffies = deadman_s * HZ + 1;
	tick();
	assert(reverted && EP(REG_HDR_META) == 0xabff1234);
	assert(EP(REG_SEQ) == SEQ_EOGRE && EP(REG_UCP_CFG) == UCP_EOGRE);
	aod_ipaseq_exit();

	reset();
	assert(!aod_ipaseq_init());
	confirm = true;
	jiffies = deadman_s * HZ + 1;
	tick();
	assert(!reverted && uplink_active());
	aod_ipaseq_exit();
	assert(EP(REG_HDR_META) == 0xabff1234 && EP(REG_SEQ) == SEQ_EOGRE);

	reset();
	assert(!aod_ipaseq_init());
	EP(REG_HDR_META) = 0x50000; /* new driver-owned mux */
	tick();
	assert(reverted && EP(REG_HDR_META) == 0x50000 && EP(REG_SEQ) == SEQ_EOGRE);
	aod_ipaseq_exit();
	assert(!votes);
	puts("Endpoint guards, mux, timeout, confirmation, unload and reconnect passed");
}
