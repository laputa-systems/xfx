/*
 * Linux replacement for the Seatbelt sandbox-exec profiles used by the frozen
 * XFX evaluator (dev/fixture.sb, dev/x3.sb, dev/consumer.sb).
 *
 * Usage mirrors sandbox-exec for the forms the evaluator uses:
 *   sandbox-exec-linux [-D key=value]... (-f policy-file | -p policy-text) program [args...]
 *
 * The policy text is parsed as S-expressions and translated to a private user
 * and mount namespace: a fresh tmpfs root exposes only the allow-listed paths,
 * bind-mounted read-only or read-write, with denied note paths overlaid. The
 * helper then pivots into that root, drops root capabilities, installs seccomp
 * filters for the operations that Seatbelt answers with send-signal SIGKILL
 * (process-fork in fixture.sb, network-outbound in the fault policy) and execs
 * the subject in place, preserving pid, process group and signal semantics.
 *
 * Seatbelt semantics with no exact Linux equivalent:
 * - process-exec allow rules are enforced by visibility: only allow-listed
 *   binaries and their library directories exist in the new root, and data
 *   directories are mounted noexec.
 * - file-read* and file-write* allow rules are enforced by mount namespace mounts.
 * - deny file-read* / file-write* on the note path are enforced by a 000-mode
 *   placeholder file or a read-only bind mount; a denied attempt fails with an
 *   access error instead of send-signal SIGKILL. The frozen projections do not
 *   assert a sandbox death for note access; they assert the application policy
 *   refusal, which runs first on both platforms.
 * - deny process-fork with send-signal SIGKILL becomes a seccomp kill (the
 *   kernel reports SIGSYS); no projection asserts that signal.
 * - allow network-outbound to one endpoint is not enforceable without a
 *   packet filter or namespaces that would also break the fixture listener,
 *   so normal profiles keep the shared network namespace; the only network
 *   denial projection (the fault policy) uses a seccomp kill on connect and a
 *   parent that re-raises SIGKILL so the driver observes the frozen SIGKILL
 *   projection unchanged.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/mount.h>
#include <linux/securebits.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef SYS_mount_setattr
#define SYS_mount_setattr 442
#endif
#ifndef MOUNT_ATTR_RDONLY
#define MOUNT_ATTR_RDONLY 0x00000001
#define MOUNT_ATTR_NOSUID 0x00000002
#define MOUNT_ATTR_NODEV 0x00000004
#define MOUNT_ATTR_NOEXEC 0x00000008
#endif
#ifndef AT_RECURSIVE
#define AT_RECURSIVE 0x8000
#endif
#ifndef SECBIT_NOROOT
#define SECBIT_NOROOT 0x01
#define SECBIT_NOROOT_LOCKED 0x02
#define SECBIT_NO_SETUID_FIXUP 0x04
#define SECBIT_NO_SETUID_FIXUP_LOCKED 0x08
#endif

#define MAX_PARAMS 64
#define MAX_RULES 128
#define MAX_SPECS 128
#define MAX_PATHS 128

typedef struct { char *key; char *value; } Param;

typedef struct Node {
  int list;
  char *text;
  int count;
  struct Node **items;
} Node;

typedef struct {
  char *path;
  int rw;
  int noexec;
  int recursive;
} Spec;

static Param params[MAX_PARAMS];
static int param_count;

static char *exec_allow[MAX_PATHS];
static int exec_allow_count;

static char *read_literals[MAX_PATHS];
static int read_literal_count;
static char *read_subpaths[MAX_PATHS];
static int read_subpath_count;
static char *write_literals[MAX_PATHS];
static int write_literal_count;
static char *write_subpaths[MAX_PATHS];
static int write_subpath_count;
static char *deny_read_literals[MAX_PATHS];
static int deny_read_count;
static char *deny_write_literals[MAX_PATHS];
static int deny_write_count;

static int process_fork_allow;
static int process_fork_kill;
static int network_allow;
static int network_kill;

static Spec specs[MAX_SPECS];
static int spec_count;

static void die(const char *format, ...) {
  va_list args;
  va_start(args, format);
  fprintf(stderr, "sandbox-exec-linux: ");
  vfprintf(stderr, format, args);
  fprintf(stderr, "\n");
  va_end(args);
  exit(125);
}

static void *xmalloc(size_t size) {
  void *value = malloc(size);
  if (!value) die("out of memory");
  return value;
}

static char *xstrdup(const char *value) {
  char *copy = strdup(value);
  if (!copy) die("out of memory");
  return copy;
}

static const char *param_get(const char *key) {
  for (int i = 0; i < param_count; i++) {
    if (strcmp(params[i].key, key) == 0) return params[i].value;
  }
  return NULL;
}

static char *lexnorm(const char *path) {
  if (!path || path[0] != '/') die("expected an absolute path: %s", path ? path : "(null)");
  char *input = xstrdup(path);
  char **parts = xmalloc(sizeof(char *) * (strlen(input) + 2));
  int count = 0;
  char *cursor = input;
  while (*cursor) {
    while (*cursor == '/') cursor++;
    if (!*cursor) break;
    char *start = cursor;
    while (*cursor && *cursor != '/') cursor++;
    if (*cursor) *cursor++ = '\0';
    if (strcmp(start, ".") == 0) continue;
    if (strcmp(start, "..") == 0) {
      if (count > 0) count--;
      continue;
    }
    parts[count++] = start;
  }
  size_t length = 1;
  for (int i = 0; i < count; i++) length += strlen(parts[i]) + 1;
  char *result = xmalloc(length + 1);
  char *out = result;
  if (count == 0) {
    *out++ = '/';
  } else {
    for (int i = 0; i < count; i++) {
      *out++ = '/';
      size_t n = strlen(parts[i]);
      memcpy(out, parts[i], n);
      out += n;
    }
  }
  *out = '\0';
  free(parts);
  free(input);
  return result;
}

/* ---------- S-expression policy parser ---------- */

static Node *node_new(int list) {
  Node *node = xmalloc(sizeof(Node));
  memset(node, 0, sizeof(*node));
  node->list = list;
  return node;
}

static void node_push(Node *node, Node *child) {
  node->items = realloc(node->items, sizeof(Node *) * (size_t)(node->count + 1));
  if (!node->items) die("out of memory");
  node->items[node->count++] = child;
}

static Node *node_atom(const char *text, size_t length) {
  Node *node = node_new(0);
  node->text = xmalloc(length + 1);
  memcpy(node->text, text, length);
  node->text[length] = '\0';
  return node;
}

static void skip_space(const char **cursor) {
  while (**cursor && (**cursor == ' ' || **cursor == '\n' || **cursor == '\t' || **cursor == '\r')) (*cursor)++;
}

static Node *parse_expr(const char **cursor) {
  skip_space(cursor);
  if (**cursor == '(') {
    (*cursor)++;
    Node *list = node_new(1);
    for (;;) {
      skip_space(cursor);
      if (**cursor == '\0') die("unterminated policy list");
      if (**cursor == ')') {
        (*cursor)++;
        return list;
      }
      node_push(list, parse_expr(cursor));
    }
  }
  if (**cursor == '"') {
    (*cursor)++;
    const char *start = *cursor;
    size_t length = 0;
    while (**cursor && **cursor != '"') {
      if (**cursor == '\\' && (*cursor)[1]) (*cursor)++;
      (*cursor)++;
      length++;
    }
    if (**cursor != '"') die("unterminated policy string");
    Node *node = node_atom(start, length);
    (*cursor)++;
    return node;
  }
  const char *start = *cursor;
  while (**cursor && **cursor != ' ' && **cursor != '\n' && **cursor != '\t' && **cursor != '\r' && **cursor != '(' && **cursor != ')' && **cursor != '"') (*cursor)++;
  if (*cursor == start) die("unexpected policy character %c", **cursor);
  return node_atom(start, (size_t)(*cursor - start));
}

static Node *parse_policy(const char *text) {
  const char *cursor = text;
  Node *root = node_new(1);
  for (;;) {
    skip_space(&cursor);
    if (!*cursor) break;
    node_push(root, parse_expr(&cursor));
  }
  return root;
}

static int node_is(const Node *node, const char *text) {
  return node && !node->list && strcmp(node->text, text) == 0;
}

static char *resolve_value(const Node *node) {
  if (!node) die("missing policy value");
  if (!node->list) return xstrdup(node->text);
  if (node->count >= 2 && node_is(node->items[0], "param")) {
    const char *key = node->items[1]->text;
    const char *value = param_get(key);
    if (!value) die("policy references unknown param %s", key);
    return xstrdup(value);
  }
  die("unsupported policy value");
  return NULL;
}

static int has_send_kill(const Node *rule) {
  for (int i = 0; i < rule->count; i++) {
    const Node *item = rule->items[i];
    if (!item->list || item->count < 2 || !node_is(item->items[0], "with")) continue;
    int signal_name = 0, sigkill = 0;
    for (int j = 1; j < item->count; j++) {
      if (node_is(item->items[j], "send-signal")) signal_name = 1;
      if (node_is(item->items[j], "SIGKILL")) sigkill = 1;
    }
    if (signal_name && sigkill) return 1;
  }
  return 0;
}

static void add_path(char **list, int *count, char *value) {
  if (*count >= MAX_PATHS) die("too many policy paths");
  list[(*count)++] = value;
}

static void handle_file_rule(const Node *rule, int allow, int read) {
  int kill = has_send_kill(rule);
  for (int i = 0; i < rule->count; i++) {
    const Node *filter = rule->items[i];
    if (!filter->list || filter->count < 2) continue;
    if (node_is(filter->items[0], "literal")) {
      char *value = resolve_value(filter->items[1]);
      if (allow) add_path(read ? read_literals : write_literals, read ? &read_literal_count : &write_literal_count, value);
      else if (read) add_path(deny_read_literals, &deny_read_count, value);
      else add_path(deny_write_literals, &deny_write_count, value);
      (void)kill;
    } else if (node_is(filter->items[0], "subpath")) {
      char *value = resolve_value(filter->items[1]);
      if (allow) add_path(read ? read_subpaths : write_subpaths, read ? &read_subpath_count : &write_subpath_count, value);
      else die("unsupported deny subpath rule: %s", value);
    }
  }
}

static void parse_rules(Node *root) {
  for (int i = 0; i < root->count; i++) {
    Node *rule = root->items[i];
    if (!rule->list || rule->count < 2) continue;
    if (!node_is(rule->items[0], "allow") && !node_is(rule->items[0], "deny")) continue;
    int allow = node_is(rule->items[0], "allow");
    int cursor = 1;
    while (cursor < rule->count && !rule->items[cursor]->list) {
      const char *op = rule->items[cursor]->text;
      if (strcmp(op, "default") == 0) {
        cursor++;
        continue;
      }
      if (strcmp(op, "process-exec") == 0) {
        if (allow) {
          for (int j = cursor + 1; j < rule->count && rule->items[j]->list; j++) {
            Node *filter = rule->items[j];
            if (filter->count >= 2 && node_is(filter->items[0], "literal")) add_path(exec_allow, &exec_allow_count, resolve_value(filter->items[1]));
          }
        }
      } else if (strcmp(op, "process-fork") == 0) {
        if (allow) process_fork_allow = 1;
        else if (has_send_kill(rule)) process_fork_kill = 1;
      } else if (strcmp(op, "file-read*") == 0) {
        handle_file_rule(rule, allow, 1);
      } else if (strcmp(op, "file-write*") == 0) {
        handle_file_rule(rule, allow, 0);
      } else if (strcmp(op, "network-outbound") == 0) {
        if (allow) network_allow = 1;
        else if (has_send_kill(rule)) network_kill = 1;
      }
      cursor++;
    }
  }
  (void)process_fork_allow;
  (void)network_allow;
}

/* ---------- Linux path translation and mounts ---------- */

static int path_exists(const char *path) {
  struct stat st;
  return lstat(path, &st) == 0;
}

static int is_directory(const char *path) {
  struct stat st;
  return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static void add_spec(const char *src, const char *dst, int rw, int noexec, int recursive);

static void add_spec_dir(const char *path, int rw, int noexec, int recursive) {
  if (!path_exists(path)) return;
  char *real = realpath(path, NULL);
  if (!real) return;
  if (!is_directory(real)) {
    free(real);
    return;
  }
  add_spec(real, path, rw, noexec, recursive);
  free(real);
}

static void add_spec_file(const char *path, int rw, int noexec) {
  if (!path_exists(path)) return;
  char *real = realpath(path, NULL);
  if (!real) return;
  if (is_directory(real)) {
    free(real);
    return;
  }
  add_spec(real, path, rw, noexec, 0);
  free(real);
}

static void add_linux_dir(const char *path, int noexec, int recursive) {
  if (strcmp(path, "/usr/lib") == 0) {
    add_spec_dir("/usr/lib", 0, 0, 1);
    add_spec_dir("/lib", 0, 0, 1);
    return;
  }
  if (strcmp(path, "/usr/local/lib") == 0) {
    add_spec_dir("/usr/local/lib", 0, 0, 1);
    return;
  }
  if (strcmp(path, "/opt/homebrew/lib") == 0 || strcmp(path, "/System") == 0) return;
  if (strcmp(path, "/private/etc") == 0) {
    add_spec_dir("/etc", 0, 1, 1);
    return;
  }
  add_spec_dir(path, 0, noexec, recursive);
}

static void add_devices(void) {
  static const char *devices[] = {"/dev/null", "/dev/zero", "/dev/full", "/dev/random", "/dev/urandom", "/dev/tty", NULL};
  for (int i = 0; devices[i]; i++) add_spec_file(devices[i], 0, 1);
}

static void add_exec_files(void) {
  for (int i = 0; i < exec_allow_count; i++) add_spec_file(exec_allow[i], 0, 0);
}

static void build_specs(void) {
  for (int i = 0; i < read_literal_count; i++) {
    int exec = 0;
    for (int j = 0; j < exec_allow_count; j++) if (strcmp(read_literals[i], exec_allow[j]) == 0) exec = 1;
    add_spec_file(read_literals[i], 0, exec ? 0 : 1);
  }
  for (int i = 0; i < read_subpath_count; i++) {
    const char *path = read_subpaths[i];
    if (strcmp(path, "/dev") == 0) {
      add_devices();
      continue;
    }
    add_linux_dir(path, 1, 0);
  }
  for (int i = 0; i < write_literal_count; i++) {
    if (strcmp(write_literals[i], "/dev/null") == 0) add_spec_file("/dev/null", 1, 1);
    else add_spec_file(write_literals[i], 1, 1);
  }
  for (int i = 0; i < write_subpath_count; i++) add_spec_dir(write_subpaths[i], 1, 1, 0);
  add_exec_files();
  for (int i = 0; i < deny_write_count; i++) add_spec_file(deny_write_literals[i], 0, 1);
}

static char *spec_source[MAX_SPECS];

static void add_spec(const char *src, const char *dst, int rw, int noexec, int recursive) {
  char *target = lexnorm(dst);
  for (int i = 0; i < spec_count; i++) {
    if (strcmp(specs[i].path, target) == 0) {
      specs[i].rw = specs[i].rw || rw;
      specs[i].noexec = specs[i].noexec && noexec;
      specs[i].recursive = specs[i].recursive || recursive;
      free(target);
      return;
    }
  }
  if (spec_count >= MAX_SPECS) die("too many mounts");
  specs[spec_count].path = target;
  specs[spec_count].rw = rw;
  specs[spec_count].noexec = noexec;
  specs[spec_count].recursive = recursive;
  spec_source[spec_count] = xstrdup(src);
  spec_count++;
}

static void add_spec_override(const char *src, const char *dst, int rw, int noexec, int recursive) {
  char *target = lexnorm(dst);
  for (int i = 0; i < spec_count; i++) {
    if (strcmp(specs[i].path, target) == 0) {
      specs[i].rw = rw;
      specs[i].noexec = noexec;
      specs[i].recursive = recursive;
      free(spec_source[i]);
      spec_source[i] = xstrdup(src);
      free(target);
      return;
    }
  }
  free(target);
  add_spec(src, dst, rw, noexec, recursive);
}

static char *g_root;

static void mkdir_p_target(const char *path, int create_last) {
  size_t length = strlen(path);
  char *buffer = xmalloc(length + 1);
  memcpy(buffer, path, length + 1);
  for (size_t i = 1; i < length; i++) {
    if (buffer[i] != '/') continue;
    buffer[i] = '\0';
    if (mkdir(buffer, 0755) != 0 && errno != EEXIST) die("mkdir %s: %s", buffer, strerror(errno));
    buffer[i] = '/';
  }
  if (create_last) {
    if (mkdir(buffer, 0755) != 0 && errno != EEXIST) die("mkdir %s: %s", buffer, strerror(errno));
  }
  free(buffer);
}

static void ensure_target_file(const char *path) {
  struct stat st;
  if (lstat(path, &st) == 0) return;
  char *parent = xstrdup(path);
  char *slash = strrchr(parent, '/');
  if (!slash) die("bad target %s", path);
  *slash = '\0';
  mkdir_p_target(parent, 1);
  free(parent);
  int fd = open(path, O_CREAT | O_RDWR, 0644);
  if (fd < 0) die("create target %s: %s", path, strerror(errno));
  close(fd);
}

static void sort_specs(void) {
  /* Sort paths but keep source paths paired: rebuild in a small parallel bubble sort. */
  for (int i = 0; i < spec_count; i++) {
    for (int j = i + 1; j < spec_count; j++) {
      Spec a = specs[i], b = specs[j];
      size_t al = strlen(a.path), bl = strlen(b.path);
      int swap = (al > bl) || (al == bl && strcmp(a.path, b.path) > 0);
      if (swap) {
        specs[i] = b; specs[j] = a;
        char *tmp = spec_source[i]; spec_source[i] = spec_source[j]; spec_source[j] = tmp;
      }
    }
  }
}

static void apply_mount_attr(const char *path, const Spec *spec) {
  uint64_t set = MOUNT_ATTR_NOSUID;
  if (!spec->rw) set |= MOUNT_ATTR_RDONLY;
  if (spec->noexec) set |= MOUNT_ATTR_NOEXEC;
  struct mount_attr attr;
  memset(&attr, 0, sizeof(attr));
  attr.attr_set = set;
  int flags = spec->recursive ? AT_RECURSIVE : 0;
  long rc = syscall(SYS_mount_setattr, AT_FDCWD, path, flags, &attr, sizeof(attr));
  if (rc == 0) return;
  if (spec->recursive) {
    /* Fall back to remounting the top mount; nested system mounts are uncommon. */
  }
  unsigned long mount_flags = MS_BIND | MS_REMOUNT | MS_NOSUID | (!spec->rw ? MS_RDONLY : 0) | (spec->noexec ? MS_NOEXEC : 0);
  if (mount(NULL, path, NULL, mount_flags, NULL) != 0) die("remount %s: %s", path, strerror(errno));
}

static void mount_all(void) {
  for (int i = 0; i < spec_count; i++) {
    const char *target = specs[i].path;
    const char *source = spec_source[i];
    char *full = xmalloc(strlen(g_root) + strlen(target) + 2);
    sprintf(full, "%s%s", g_root, target);
    if (is_directory(source)) {
      mkdir_p_target(full, 1);
      if (mount(source, full, NULL, MS_BIND | MS_REC, NULL) != 0) die("bind %s -> %s: %s", source, full, strerror(errno));
    } else {
      if (lstat(full, &(struct stat){0}) != 0) {
        /* Only create file mounts whose parents are under the private tmpfs. */
        ensure_target_file(full);
      }
      if (mount(source, full, NULL, MS_BIND, NULL) != 0) die("bind %s -> %s: %s", source, full, strerror(errno));
    }
    free(full);
  }
  for (int i = 0; i < spec_count; i++) {
    char *full = xmalloc(strlen(g_root) + strlen(specs[i].path) + 2);
    sprintf(full, "%s%s", g_root, specs[i].path);
    apply_mount_attr(full, &specs[i]);
    free(full);
  }
}

/* ---------- seccomp ---------- */

static void install_fork_filter(void) {
  /* Deny process creation (clone without CLONE_THREAD, clone3, fork, vfork) with a
   * kernel kill; thread creation stays allowed as it is on Darwin (process-fork
   * does not block Mach threads). */
  struct sock_filter code[24];
  int n = 0;
  code[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch));
  uint32_t arch =
#if defined(__aarch64__)
      AUDIT_ARCH_AARCH64;
#elif defined(__x86_64__)
      AUDIT_ARCH_X86_64;
#else
      0;
#endif
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 1, 0);
  code[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  code[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr));
  int slot_clone = n;
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_clone, 0, 0);
  int slot_clone3 = n;
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_clone3, 0, 0);
  int slot_fork = -1;
#ifdef __NR_fork
  slot_fork = n;
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_fork, 0, 0);
#endif
  int slot_vfork = -1;
#ifdef __NR_vfork
  slot_vfork = n;
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_vfork, 0, 0);
#endif
  code[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  int clone_check = n;
  code[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args[0]));
  code[n++] = (struct sock_filter)BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0x00010000u);
  int slot_clone_thread = n;
  code[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 0);
  int allow_thread = n;
  code[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
  int kill_at = n;
  code[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
  code[slot_clone].jt = (uint8_t)(clone_check - slot_clone - 1);
  code[slot_clone3].jt = (uint8_t)(kill_at - slot_clone3 - 1);
  if (slot_fork >= 0) code[slot_fork].jt = (uint8_t)(kill_at - slot_fork - 1);
  if (slot_vfork >= 0) code[slot_vfork].jt = (uint8_t)(kill_at - slot_vfork - 1);
  code[slot_clone_thread].jt = (uint8_t)(kill_at - slot_clone_thread - 1);
  code[slot_clone_thread].jf = (uint8_t)(allow_thread - slot_clone_thread - 1);
  struct sock_fprog program = {.len = (unsigned short)n, .filter = code};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) die("no_new_privs: %s", strerror(errno));
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) != 0) die("seccomp fork filter: %s", strerror(errno));
}

static void install_connect_filter(void) {
  struct sock_filter code[] = {
      BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
      BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_connect, 0, 1),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
      BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
  };
  struct sock_fprog program = {.len = (unsigned short)(sizeof(code) / sizeof(code[0])), .filter = code};
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) die("no_new_privs: %s", strerror(errno));
  if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &program) != 0) die("seccomp connect filter: %s", strerror(errno));
}

static void drop_capabilities(void) {
  struct __user_cap_header_struct header;
  struct __user_cap_data_struct data[2];
  memset(&header, 0, sizeof(header));
  memset(data, 0, sizeof(data));
  header.version = _LINUX_CAPABILITY_VERSION_3;
  header.pid = 0;
  if (prctl(PR_SET_SECUREBITS, SECBIT_NOROOT | SECBIT_NOROOT_LOCKED | SECBIT_NO_SETUID_FIXUP | SECBIT_NO_SETUID_FIXUP_LOCKED, 0, 0, 0) != 0)
    die("securebits: %s", strerror(errno));
  if (syscall(SYS_capset, &header, data) != 0) die("capset: %s", strerror(errno));
}

/* Avoid a link-time dependency on libcap headers by declaring capset via raw syscall above. */

int main(int argc, char **argv) {
  int argi = 1;
  const char *policy_text = NULL;
  while (argi < argc) {
    const char *arg = argv[argi];
    if (strcmp(arg, "-D") == 0) {
      if (argi + 1 >= argc) die("-D needs key=value");
      const char *pair = argv[++argi];
      const char *eq = strchr(pair, '=');
      if (!eq) die("-D value is not key=value: %s", pair);
      if (param_count >= MAX_PARAMS) die("too many params");
      params[param_count].key = xmalloc((size_t)(eq - pair) + 1);
      memcpy(params[param_count].key, pair, (size_t)(eq - pair));
      params[param_count].key[eq - pair] = '\0';
      params[param_count].value = xstrdup(eq + 1);
      param_count++;
      argi++;
    } else if (strcmp(arg, "-p") == 0) {
      if (argi + 1 >= argc) die("-p needs a policy");
      policy_text = argv[++argi];
      argi++;
    } else if (strcmp(arg, "-f") == 0) {
      if (argi + 1 >= argc) die("-f needs a policy file");
      const char *path = argv[++argi];
      int fd = open(path, O_RDONLY);
      if (fd < 0) die("open policy %s: %s", path, strerror(errno));
      struct stat st;
      if (fstat(fd, &st) != 0) die("stat policy %s: %s", path, strerror(errno));
      char *buffer = xmalloc((size_t)st.st_size + 1);
      ssize_t got = read(fd, buffer, (size_t)st.st_size);
      close(fd);
      if (got < 0) die("read policy %s: %s", path, strerror(errno));
      buffer[got] = '\0';
      policy_text = buffer;
      argi++;
    } else if (strcmp(arg, "--") == 0) {
      argi++;
      break;
    } else {
      break;
    }
  }
  if (!policy_text) die("missing -p or -f policy");
  if (argi >= argc) die("missing program");
  char **program_argv = &argv[argi];
  const char *program = program_argv[0];
  if (program[0] != '/') die("program must be an absolute path: %s", program);

  Node *policy = parse_policy(policy_text);
  parse_rules(policy);

  int allowed_exec = 0;
  char *program_real = realpath(program, NULL);
  for (int i = 0; i < exec_allow_count; i++) {
    if (strcmp(lexnorm(exec_allow[i]), lexnorm(program)) == 0) allowed_exec = 1;
    if (program_real) {
      char *allowed_real = realpath(exec_allow[i], NULL);
      if (allowed_real && strcmp(allowed_real, program_real) == 0) allowed_exec = 1;
      free(allowed_real);
    }
  }
  if (!allowed_exec) die("program %s is not allowed by process-exec", program);

  build_specs();

  int monitor = network_kill;
  if (monitor) {
    pid_t pid = fork();
    if (pid < 0) die("fork: %s", strerror(errno));
    if (pid > 0) {
      int status = 0;
      while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) die("waitpid: %s", strerror(errno));
      }
      if (WIFSIGNALED(status)) {
        int signal_number = WTERMSIG(status);
        if (signal_number == SIGSYS) signal_number = SIGKILL;
        signal(signal_number, SIG_DFL);
        raise(signal_number);
        _exit(128 + signal_number);
      }
      _exit(WEXITSTATUS(status));
    }
    prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0);
    if (getppid() == 1) _exit(137);
  }

  uid_t uid = getuid();
  gid_t gid = getgid();
  char cwd[4096];
  if (!getcwd(cwd, sizeof(cwd))) die("getcwd: %s", strerror(errno));
  /* Linux runs resolve their own executable through /proc/self/exe (Darwin uses
   * _NSGetExecutablePath). The helper execs the subject in place, so this pid is the
   * subject's pid; expose only its own proc directory read-only at /proc/self. */
  char procself[64];
  snprintf(procself, sizeof(procself), "/proc/%d", (int)getpid());
  add_spec(procself, "/proc/self", 0, 1, 0);

  if (unshare(CLONE_NEWUSER | CLONE_NEWNS) != 0) die("unshare: %s", strerror(errno));
  char map[64];
  int fd = open("/proc/self/setgroups", O_WRONLY);
  if (fd < 0) die("open setgroups: %s", strerror(errno));
  if (write(fd, "deny", 4) != 4) die("write setgroups: %s", strerror(errno));
  close(fd);
  snprintf(map, sizeof(map), "0 %d 1", (int)uid);
  fd = open("/proc/self/uid_map", O_WRONLY);
  if (fd < 0) die("open uid_map: %s", strerror(errno));
  if (write(fd, map, strlen(map)) < 0) die("write uid_map: %s", strerror(errno));
  close(fd);
  snprintf(map, sizeof(map), "0 %d 1", (int)gid);
  fd = open("/proc/self/gid_map", O_WRONLY);
  if (fd < 0) die("open gid_map: %s", strerror(errno));
  if (write(fd, map, strlen(map)) < 0) die("write gid_map: %s", strerror(errno));
  close(fd);
  if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) die("mount private: %s", strerror(errno));

  char root_template[] = "/tmp/xfx-sbx-XXXXXX";
  g_root = mkdtemp(root_template);
  if (!g_root) die("mkdtemp: %s", strerror(errno));
  if (mount("tmpfs", g_root, "tmpfs", 0, "mode=755,size=64m") != 0) die("mount tmpfs: %s", strerror(errno));

  /* Placeholder files for denied-read note paths live outside the bind tree. */
  int dummy_count = 0;
  for (int i = 0; i < deny_read_count; i++) {
    const char *note = deny_read_literals[i];
    if (!path_exists(note)) continue;
    char *dst = lexnorm(note);
    char *dummy = xmalloc(strlen(g_root) + 64);
    sprintf(dummy, "%s/.deny-%d", g_root, dummy_count++);
    int dfd = open(dummy, O_CREAT | O_WRONLY | O_EXCL, 0000);
    if (dfd < 0) die("create deny placeholder: %s", strerror(errno));
    close(dfd);
    add_spec_override(dummy, dst, 0, 1, 0);
    free(dst);
    free(dummy);
  }
  for (int i = 0; i < deny_write_count; i++) {
    /* Already added by build_specs with their real source; nothing to do. */
  }

  sort_specs();
  if (getenv("XFX_SANDBOX_DEBUG")) {
    fprintf(stderr, "debug: read_sub=%d write_sub=%d deny_read=%d deny_write=%d exec=%d specs=%d\n", read_subpath_count, write_subpath_count, deny_read_count, deny_write_count, exec_allow_count, spec_count);
    for (int i = 0; i < spec_count; i++) fprintf(stderr, "debug: spec %d %s <- %s rw=%d noexec=%d\n", i, specs[i].path, spec_source[i], specs[i].rw, specs[i].noexec);
  }
  mount_all();

  /* Remove deny-read placeholder names from the new root; the mounts hold the inodes. */
  for (int i = 0; i < dummy_count; i++) {
    char *dummy = xmalloc(strlen(g_root) + 64);
    sprintf(dummy, "%s/.deny-%d", g_root, i);
    unlink(dummy);
    free(dummy);
  }

  char *oldroot = xmalloc(strlen(g_root) + 16);
  sprintf(oldroot, "%s/.oldroot", g_root);
  if (mkdir(oldroot, 0755) != 0 && errno != EEXIST) die("mkdir oldroot: %s", strerror(errno));
  if (chdir(g_root) != 0) die("chdir root: %s", strerror(errno));
  if (syscall(SYS_pivot_root, ".", ".oldroot") != 0) die("pivot_root: %s", strerror(errno));
  if (chdir("/") != 0) die("chdir /: %s", strerror(errno));
  if (umount2("/.oldroot", MNT_DETACH) != 0) die("umount oldroot: %s", strerror(errno));
  rmdir("/.oldroot");
  chmod("/", 0755);
  if (chdir(cwd) != 0) die("chdir %s: %s", cwd, strerror(errno));

  drop_capabilities();

  if (process_fork_kill) install_fork_filter();
  if (network_kill) install_connect_filter();

  execv(program, program_argv);
  die("execv %s: %s", program, strerror(errno));
  return 126;
}
