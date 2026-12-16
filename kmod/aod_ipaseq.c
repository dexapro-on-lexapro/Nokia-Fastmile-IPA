// SPDX-License-Identifier: GPL-2.0
/*
 * aod_ipaseq: put the AOD311NK's Ethernet producer pipe (RTK_ETHERNET_PROD, IPA ep 8)
 * back on the normal IPA uplink sequencer, so LAN->WAN traffic can be NATed and routed
 * by IPA hardware instead of reaching the A7 CPU as exception 128 (UCP).
 *
 * Why (dataipa LE.UM.6.3.6.r1-10400-SDX65.0):
 *   /etc/data/ipa_config.txt = "eogre_tunnel:pppoe" (stock Airtel EoGRE product config) sets
 *   ipa3_ctx->eogre_tunnel_pppoe, so ipa3_eth_connect() marks the eth PROD pipe as
 *   client_hps_eth_index, and ipa3_cfg_ep_seq() (ipa_utils.c) then programs
 *     IPA_ENDP_INIT_UCP_CFG_n = EN | IPA_UCP_CMD_UCP_CFG_HANDLE_PPPOE_UNTAGGED_IN_TUNNEL (31)
 *     IPA_ENDP_INIT_SEQ_n     = IPA_DPS_HPS_SEQ_TYPE_DMA_UCP_2ND_PKT_PROCESS (0x17)
 *   instead of the table default for [IPA_5_0][IPA_CLIENT_RTK_ETHERNET_PROD]:
 *     IPA_DPS_HPS_SEQ_TYPE_2ND_PKT_PROCESS_PASS_NO_DEC_UCP (0x4), UCP_CFG = 0.
 *   Every uplink frame is therefore handed to the IPA uC for EoGRE/PPPoE tunnelling. No
 *   tunnel exists on a non-Airtel SIM, so the uC excepts it to the AP: 100% of ep 8
 *   traffic (ARP included) arrives as UCP exceptions and uplink is CPU-bound.
 *
 * What this module does:
 *   - maps the IPA register block (ipa-base + qcom,ipa-cfg-offset, passed by the loader
 *     from /proc/device-tree), holds an IPA clock vote around every access;
 *   - refuses unless ep's SEQ and UCP_CFG read exactly the EoGRE values above (this also
 *     proves the address arithmetic before anything is written);
 *   - with mux_id, check untagged source NAT and select the live PDN before
 *     switching SEQ. Relinquish the pipe if the driver reconfigures it;
 *   - without mux_id, retain the legacy sequencer-only experiment;
 *   - dead-man: unless "confirm" is set to Y within deadman_s seconds (default 300),
 *     restores the saved values by itself (lockout protection);
 *   - rmmod restores the saved values. A reboot restores everything.
 *
 * IPA v5.0 register offsets (ipahal_reg.c, relative to the mapped IPA_CFG base):
 *   ENDP_INIT_SEQ_n 0x103C, ENDP_INIT_UCP_CFG_n 0x1074, ENDP_INIT_HDR_METADATA_n 0x101C,
 *   ENDP_INIT_NAT_n 0x100C; stride 0x80 per endpoint.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/kthread.h>
#include <linux/delay.h>
#include <linux/err.h>
#include <linux/io.h>
#include <linux/jiffies.h>

/* Same layout as dataipa ipa_common_i.h (struct ipa_active_client_logging_info). */
struct aod_ipa_client_log {
	const char *id_string;
	char *file;
	int line;
	int type;		/* enum ipa_active_client_log_type: SIMPLE = 1 */
};
extern void ipa3_inc_client_enable_clks(struct aod_ipa_client_log *id);
extern void ipa3_dec_client_disable_clks(struct aod_ipa_client_log *id);

#define REG_NAT		0x100C
#define REG_HDR		0x1010
#define REG_HDR_META	0x101C
#define REG_SEQ		0x103C
#define REG_UCP_CFG	0x1074
#define EP_STRIDE	0x80
#define MAP_SIZE	0x2000

#define SEQ_EOGRE	0x17		/* DMA_UCP_2ND_PKT_PROCESS */
#define UCP_EOGRE	0x1001F		/* EN | HANDLE_PPPOE_UNTAGGED_IN_TUNNEL */
#define UCP_MASK	0x1FFFF
#define MUX_MASK	0x00ff0000
#define HDR_LEN_MASK	0x3000003f /* IPA 4.5+ splits the length across two fields */
#define HDR_META_OFFSET_VALID	0x40

static unsigned int mux_id;
module_param(mux_id, uint, 0444);
MODULE_PARM_DESC(mux_id, "R1 untagged PDN mux, 1..254 (0 = legacy sequencer only)");

static unsigned long ipa_reg_pa;
module_param(ipa_reg_pa, ulong, 0444);
MODULE_PARM_DESC(ipa_reg_pa, "Physical IPA_CFG base = ipa-base + qcom,ipa-cfg-offset (required)");

static unsigned int ep = 8;
module_param(ep, uint, 0444);
MODULE_PARM_DESC(ep, "IPA endpoint of RTK_ETHERNET_PROD (default 8)");

static unsigned int new_seq = 0x4;
module_param(new_seq, uint, 0444);
MODULE_PARM_DESC(new_seq, "Sequencer to install (default 0x4 = 2ND_PKT_PROCESS_PASS_NO_DEC_UCP)");

static unsigned int deadman_s = 300;
module_param(deadman_s, uint, 0444);
MODULE_PARM_DESC(deadman_s, "Auto-restore after this many seconds unless confirm=Y (0 = off)");

static bool confirm;
module_param(confirm, bool, 0644);
MODULE_PARM_DESC(confirm, "Y = keep the change (cancels the dead-man)");

static bool reassert = true;
module_param(reassert, bool, 0644);
MODULE_PARM_DESC(reassert, "Y = re-apply if the IPA driver re-programs the pipe");

static bool dryrun;
module_param(dryrun, bool, 0444);
MODULE_PARM_DESC(dryrun, "Y = only read and report, never write");

/* read-only status */
static unsigned int orig_seq, orig_ucp, orig_meta, cur_seq, cur_ucp, cur_meta, cur_nat, cur_hdr;
module_param(orig_meta, uint, 0444);
module_param(cur_hdr, uint, 0444);
module_param(orig_seq, uint, 0444);
module_param(orig_ucp, uint, 0444);
module_param(cur_seq, uint, 0444);
module_param(cur_ucp, uint, 0444);
module_param(cur_meta, uint, 0444);
module_param(cur_nat, uint, 0444);
static unsigned int applied, reasserts;
static bool reverted;
module_param(applied, uint, 0444);
module_param(reasserts, uint, 0444);
module_param(reverted, bool, 0444);

static void __iomem *regs;
static struct task_struct *task;
static unsigned long t_start;
static struct aod_ipa_client_log clog = {
	.id_string = "AOD_IPASEQ", .file = __FILE__, .line = __LINE__, .type = 1,
};

#define R(off)		readl_relaxed(regs + (off) + EP_STRIDE * ep)
#define W(off, v)	writel_relaxed((v), regs + (off) + EP_STRIDE * ep)
/*
 * Order a register write: dsb(st) is inline asm. Do NOT use wmb(): a vanilla multiplatform
 * build enables CACHE_L2X0/ARM_HEAVY_MB and turns wmb() into a call to arm_heavy_mb, which the
 * SDX65 kernel does not have (insmod would fail with "Unknown symbol"). The read-back makes
 * sure the posted write reached the IPA before we continue.
 */
#define FLUSH(off)	do { dsb(st); (void)R(off); } while (0)

static void clk_on(void)  { ipa3_inc_client_enable_clks(&clog); }
static void clk_off(void) { ipa3_dec_client_disable_clks(&clog); }

/* call with clocks on */
static void snapshot(void)
{
	cur_seq = R(REG_SEQ);
	cur_ucp = R(REG_UCP_CFG);
	cur_meta = R(REG_HDR_META);
	cur_nat = R(REG_NAT);
	cur_hdr = R(REG_HDR);
}

static bool untagged_snat(void)
{
	return (cur_nat & 3) == 1 &&
		(cur_hdr & (HDR_LEN_MASK | HDR_META_OFFSET_VALID)) == 14;
}

static bool uplink_active(void)
{
	return cur_seq == new_seq && !cur_ucp && untagged_snat() &&
		(cur_meta & MUX_MASK) == (mux_id << 16);
}

static void install(void)
{
	/* Same field as ipa3_cfg_ep_metadata(). The XLAT filter matches it
	 * BEFORE source NAT can supply the PDN's own metadata.
	 */
	if (mux_id && (orig_meta & MUX_MASK) != (mux_id << 16)) {
		W(REG_HDR_META, (orig_meta & ~MUX_MASK) | (mux_id << 16));
		FLUSH(REG_HDR_META);
	}
	W(REG_SEQ, new_seq);
	FLUSH(REG_SEQ);
	W(REG_UCP_CFG, 0);
	FLUSH(REG_UCP_CFG);
	applied++;
}

static void restore(void)
{
	u32 meta;

	/* Don't overwrite a new endpoint configuration on reconnect. */
	if (!mux_id || R(REG_UCP_CFG) == 0) {
		W(REG_UCP_CFG, orig_ucp);
		FLUSH(REG_UCP_CFG);
	}
	if (!mux_id || R(REG_SEQ) == new_seq) {
		W(REG_SEQ, orig_seq);
		FLUSH(REG_SEQ);
	}
	if (!mux_id || (orig_meta & MUX_MASK) == (mux_id << 16))
		return;
	meta = R(REG_HDR_META);
	if ((meta & MUX_MASK) == (mux_id << 16)) {
		W(REG_HDR_META, (meta & ~MUX_MASK) | (orig_meta & MUX_MASK));
		FLUSH(REG_HDR_META);
	}
}

static int aod_ipaseq_fn(void *unused)
{
	while (!kthread_should_stop()) {
		msleep_interruptible(1000);
		if (kthread_should_stop() || reverted || dryrun)
			continue;

		clk_on();
		snapshot();
		if (mux_id && !uplink_active()) {
			restore();
			snapshot();
			reverted = true;
			pr_warn("aod_ipaseq: endpoint changed, ending uplink trial\n");
		} else if (deadman_s && !READ_ONCE(confirm) &&
		    time_after(jiffies, t_start + deadman_s * HZ)) {
			restore();
			snapshot();
			reverted = true;
			pr_warn("aod_ipaseq: dead-man expired (no confirm in %us): restored seq=0x%x ucp=0x%x\n",
				deadman_s, cur_seq, cur_ucp);
		} else if (READ_ONCE(reassert) &&
			   (cur_seq & 0xFF) == SEQ_EOGRE) {
			/* the driver re-ran ipa3_cfg_ep_seq (pipe reconnect) */
			install();
			snapshot();
			reasserts++;
			pr_info("aod_ipaseq: pipe re-programmed by driver; re-applied (#%u)\n",
				reasserts);
		}
		clk_off();
	}
	return 0;
}

static int __init aod_ipaseq_init(void)
{
	if (!ipa_reg_pa || (ipa_reg_pa & 0xFFF) || ep > 30) {
		pr_err("aod_ipaseq: bad ipa_reg_pa=%lx / ep=%u\n", ipa_reg_pa, ep);
		return -EINVAL;
	}
	if (new_seq == SEQ_EOGRE || new_seq > 0xFF) {
		pr_err("aod_ipaseq: bad new_seq 0x%x\n", new_seq);
		return -EINVAL;
	}
	if (mux_id && (mux_id >= 255 || ep != 8 || ipa_reg_pa != 0x3f40000 ||
		       new_seq != 4 || !deadman_s || confirm))
		return -EINVAL;
	regs = ioremap(ipa_reg_pa, MAP_SIZE);
	if (!regs)
		return -ENOMEM;

	clk_on();
	snapshot();
	orig_seq = cur_seq;
	orig_ucp = cur_ucp;
	orig_meta = cur_meta;
	pr_info("aod_ipaseq: ep%u seq=0x%x ucp_cfg=0x%x hdr_meta=0x%x nat=0x%x\n",
		ep, cur_seq, cur_ucp, cur_meta, cur_nat);

	if (dryrun) {
		clk_off();
		pr_info("aod_ipaseq: dryrun, nothing written\n");
		return 0;	/* stay loaded so the values can be read from sysfs */
	}
	if ((orig_seq & 0xFF) != SEQ_EOGRE || (orig_ucp & UCP_MASK) != UCP_EOGRE) {
		clk_off();
		iounmap(regs);
		pr_err("aod_ipaseq: ep%u is not in the EoGRE state (seq 0x%x, ucp 0x%x); refusing\n",
		       ep, orig_seq, orig_ucp);
		return -ENODEV;
	}
	if (mux_id && !untagged_snat()) {
		pr_err("aod_ipaseq: expected untagged source NAT (hdr=%x nat=%x)\n",
		       cur_hdr, cur_nat);
		clk_off();
		iounmap(regs);
		return -ENODEV;
	}
	install();
	snapshot();
	if (mux_id && !uplink_active()) {
		restore();
		clk_off();
		iounmap(regs);
		return -EIO;
	}
	clk_off();
	pr_info("aod_ipaseq: installed seq=0x%x ucp_cfg=0x%x (dead-man %us unless confirm=Y)\n",
		cur_seq, cur_ucp, deadman_s);

	t_start = jiffies;
	task = kthread_run(aod_ipaseq_fn, NULL, "aod_ipaseq");
	if (IS_ERR(task)) {
		clk_on();
		restore();
		clk_off();
		iounmap(regs);
		return PTR_ERR(task);
	}
	return 0;
}

static void __exit aod_ipaseq_exit(void)
{
	if (task)
		kthread_stop(task);
	if (!dryrun && !reverted) {
		clk_on();
		restore();
		snapshot();
		clk_off();
		pr_info("aod_ipaseq: unloaded, restored seq=0x%x ucp_cfg=0x%x\n",
			cur_seq, cur_ucp);
	}
	iounmap(regs);
}

module_init(aod_ipaseq_init);
module_exit(aod_ipaseq_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("AOD311NK: normal IPA uplink sequencer on the RTK eth producer (undo EoGRE UCP)");
