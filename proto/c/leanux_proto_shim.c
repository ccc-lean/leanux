/* leanux proto shim：Net2 探測（nftables/WireGuard/nl80211/SocketCAN/Bluetooth）
   只做 socket 建立探測與 generic netlink family 解析，解析邏輯在 Lean。 */
#include <lean/lean.h>
#include <sys/socket.h>
#include <linux/netlink.h>
#include <linux/genetlink.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <stdlib.h>

/* socket(family,type,proto) 探測：成功回 0 並關閉，失敗回 errno。 */
LEAN_EXPORT lean_obj_res leanux_proto_probe(uint32_t family, uint32_t type,
                                            uint32_t proto, lean_obj_arg w) {
  (void)w;
  int fd = socket((int)family, (int)type, (int)proto);
  if (fd < 0)
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)errno));
  close(fd);
  return lean_io_result_mk_ok(lean_box_uint32(0));
}

/* generic netlink CTRL_CMD_GETFAMILY：回 family id（>0），失敗回 -errno。 */
LEAN_EXPORT lean_obj_res leanux_proto_genl_family(lean_obj_arg name_obj, lean_obj_arg w) {
  (void)w;
  const char *name = lean_string_cstr(name_obj);
  int fd = socket(AF_NETLINK, SOCK_RAW, NETLINK_GENERIC);
  if (fd < 0) return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(-errno)));
  struct {
    struct nlmsghdr nlh;
    struct genlmsghdr genl;
    char attrs[128];
  } req;
  memset(&req, 0, sizeof(req));
  size_t nlen = strlen(name) + 1;
  size_t attr_len = NLA_HDRLEN + nlen;
  size_t attr_pad = (attr_len + 3) & ~3u;
  req.nlh.nlmsg_len = NLMSG_LENGTH(sizeof(struct genlmsghdr)) + attr_pad;
  req.nlh.nlmsg_type = GENL_ID_CTRL;
  req.nlh.nlmsg_flags = NLM_F_REQUEST;
  req.nlh.nlmsg_seq = 1;
  req.genl.cmd = CTRL_CMD_GETFAMILY;
  req.genl.version = 1;
  struct nlattr *na = (struct nlattr *)req.attrs;
  na->nla_type = CTRL_ATTR_FAMILY_NAME;
  na->nla_len = (unsigned short)attr_len;
  memcpy(req.attrs + NLA_HDRLEN, name, nlen);
  struct sockaddr_nl sa;
  memset(&sa, 0, sizeof(sa));
  sa.nl_family = AF_NETLINK;
  if (sendto(fd, &req, req.nlh.nlmsg_len, 0,
             (struct sockaddr *)&sa, sizeof(sa)) < 0) {
    int e = errno; close(fd);
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(-e)));
  }
  char buf[8192];
  ssize_t n = recv(fd, buf, sizeof(buf), 0);
  if (n < 0) {
    int e = errno; close(fd);
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(-e)));
  }
  close(fd);
  struct nlmsghdr *nlh = (struct nlmsghdr *)buf;
  if (!NLMSG_OK(nlh, (unsigned)n)) return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(-EPROTO)));
  if (nlh->nlmsg_type == NLMSG_ERROR) {
    struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(nlh);
    return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(err->error))); /* 負 errno */
  }
  struct genlmsghdr *genl = (struct genlmsghdr *)NLMSG_DATA(nlh);
  char *attrs = (char *)genl + GENL_HDRLEN;
  int alen = (int)nlh->nlmsg_len - (int)NLMSG_LENGTH(GENL_HDRLEN);
  while (alen >= (int)NLA_HDRLEN) {
    struct nlattr *a = (struct nlattr *)attrs;
    if (a->nla_len < NLA_HDRLEN) break;
    if (a->nla_type == CTRL_ATTR_FAMILY_ID && a->nla_len >= NLA_HDRLEN + 2) {
      unsigned short id;
      memcpy(&id, attrs + NLA_HDRLEN, 2);
      return lean_io_result_mk_ok(lean_box_uint32(id));
    }
    int step = (a->nla_len + 3) & ~3;
    attrs += step; alen -= step;
  }
  return lean_io_result_mk_ok(lean_box_uint32((uint32_t)(int32_t)(-ENOENT)));
}
