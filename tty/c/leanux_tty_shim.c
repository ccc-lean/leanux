/* leanux Tty C shim：termios raw mode / TIOCGWINSZ / isatty / 讀鍵位元組。
 * Lean 端只看到 Int32/UInt32/Bool/ByteArray/String。 */
#define _GNU_SOURCE
#include <lean/lean.h>
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

static char last_error[512];
static void set_err(const char* w){snprintf(last_error,sizeof(last_error),"%s: %s (errno=%d)",w,strerror(errno),errno);}
static lean_obj_res ok_bool(int v){return lean_io_result_mk_ok(lean_box(v?1:0));}
static lean_obj_res ok_u32(uint32_t v){return lean_io_result_mk_ok(lean_box_uint32(v));}
static lean_obj_res ok_bytes(const uint8_t*p,size_t n){lean_obj_res a=lean_alloc_sarray(1,n,n);if(n)memcpy(lean_sarray_cptr(a),p,n);return lean_io_result_mk_ok(a);}

LEAN_EXPORT lean_obj_res leanux_tty_last_error(lean_obj_arg w){(void)w;return lean_io_result_mk_ok(lean_mk_string(last_error));}
LEAN_EXPORT lean_obj_res leanux_tty_isatty(int32_t fd,lean_obj_arg w){(void)w;return ok_bool(isatty(fd));}

/* winsize 打包：rows<<16 | cols；失敗回 0 並設 last_error。 */
LEAN_EXPORT lean_obj_res leanux_tty_winsize(int32_t fd,lean_obj_arg w){
  (void)w; struct winsize ws; memset(&ws,0,sizeof(ws));
  if(ioctl(fd,TIOCGWINSZ,&ws)!=0){set_err("ioctl TIOCGWINSZ");return ok_u32(0);}
  return ok_u32(((uint32_t)ws.ws_row<<16)|(uint32_t)ws.ws_col);
}

static struct termios saved; static int saved_fd=-1; static int have_saved=0;
/* 進入 raw mode（cfmakeraw），保存原設定供 restore。 */
LEAN_EXPORT lean_obj_res leanux_tty_raw_mode(int32_t fd,lean_obj_arg w){
  (void)w;
  if(tcgetattr(fd,&saved)!=0){set_err("tcgetattr");return ok_bool(0);}
  struct termios raw=saved; cfmakeraw(&raw);
  raw.c_cc[VMIN]=0; raw.c_cc[VTIME]=1;
  if(tcsetattr(fd,TCSANOW,&raw)!=0){set_err("tcsetattr raw");return ok_bool(0);}
  saved_fd=fd; have_saved=1; return ok_bool(1);
}
LEAN_EXPORT lean_obj_res leanux_tty_restore(int32_t fd,lean_obj_arg w){
  (void)w;
  if(!have_saved||fd!=saved_fd){snprintf(last_error,sizeof(last_error),"restore: no saved termios for fd %d",fd);return ok_bool(0);}
  if(tcsetattr(fd,TCSANOW,&saved)!=0){set_err("tcsetattr restore");return ok_bool(0);}
  have_saved=0; saved_fd=-1; return ok_bool(1);
}
/* poll timeout 後 read 至多 maxBytes；逾時/EOF 回空 ByteArray。 */
LEAN_EXPORT lean_obj_res leanux_tty_read_bytes(int32_t fd,uint32_t max_bytes,int32_t timeout_ms,lean_obj_arg w){
  (void)w;
  struct pollfd pfd={.fd=fd,.events=POLLIN};
  int r=poll(&pfd,1,timeout_ms);
  if(r<0){set_err("poll");return ok_bytes(NULL,0);}
  if(r==0)return ok_bytes(NULL,0);
  uint8_t buf[4096]; size_t want=max_bytes<sizeof(buf)?max_bytes:sizeof(buf);
  ssize_t n=read(fd,buf,want);
  if(n<0){set_err("read");return ok_bytes(NULL,0);}
  return ok_bytes(buf,(size_t)n);
}
