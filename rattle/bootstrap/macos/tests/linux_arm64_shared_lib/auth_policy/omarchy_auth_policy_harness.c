// Copyright 2026 Anthropic PBC
// SPDX-License-Identifier: Apache-2.0
//
// C17 test harness mirroring `omarchy-mobile-auth-policy.c` (AUTH_POLICY_TEST mode),
// delegating every security policy decision to the AnTT-proved Rattle C-ABI library
// (`libauth_policy_proved.a` / `libauth_policy_proved.so` / `libauth_policy_proved.dylib`).

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define BOOT_CAP 80
#define PATH_CAP 4096
#define REASON_CAP 40
#define MAX_BIOMETRIC_FAILURES 5
#define PRIMARY_TIMEOUT_SECONDS (72LL * 60LL * 60LL)
#define MAX_VALID_TIMESTAMP 1000000000000LL

// Exact #[repr(C)] layout matching `auth_policy_proved.rt::PolicyState` (24 bytes)
struct rattle_policy_state {
  uint8_t boot_matches;
  uint64_t last_primary;
  uint32_t biometric_failures;
  uint8_t primary_required;
};

extern uint8_t rattle_auth_policy_eval(
    uint8_t boot_matches,
    uint64_t last_primary,
    uint32_t biometric_failures,
    uint8_t primary_required,
    uint64_t now);
extern struct rattle_policy_state rattle_auth_policy_on_failure(
    struct rattle_policy_state s);
extern struct rattle_policy_state rattle_auth_policy_on_enroll_change(
    struct rattle_policy_state s, uint64_t now);
extern struct rattle_policy_state rattle_auth_policy_on_security_change(
    struct rattle_policy_state s);

struct policy_state {
  char boot_id[BOOT_CAP];
  long long last_primary;
  unsigned int biometric_failures;
  bool primary_required;
  char required_reason[REASON_CAP];
};

static void fail_json(const char *code, const char *message) {
  printf("{\"ok\":false,\"code\":\"%s\",\"message\":\"%s\"}\n", code, message);
}

static bool safe_name(const char *value) {
  if (value == NULL || *value == '\0') return false;
  for (const unsigned char *p = (const unsigned char *)value; *p; ++p)
    if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') ||
          (*p >= '0' && *p <= '9') || *p == '_' || *p == '-'))
      return false;
  return true;
}

static bool copy_field(char *destination, size_t capacity, const char *source) {
  size_t length = strnlen(source, capacity);
  if (length == 0 || length >= capacity) return false;
  memcpy(destination, source, length);
  destination[length] = '\0';
  return true;
}

static bool actor(struct passwd **account) {
  const char *name = getenv("OMARCHY_AUTH_POLICY_TEST_USER");
  if (name == NULL) name = getenv("USER");
  *account = name == NULL ? NULL : getpwnam(name);
  return *account != NULL;
}

static const char *state_root(void) {
  const char *root = getenv("OMARCHY_AUTH_POLICY_TEST_ROOT");
  return root != NULL && *root != '\0' ? root : "/tmp/omarchy-auth-policy-test";
}

static long long now_seconds(void) {
  const char *value = getenv("OMARCHY_AUTH_POLICY_TEST_NOW");
  if (value != NULL && *value != '\0') return strtoll(value, NULL, 10);
  return (long long)time(NULL);
}

static bool read_boot_id(char output[BOOT_CAP]) {
  const char *value = getenv("OMARCHY_AUTH_POLICY_TEST_BOOT_ID");
  if (value != NULL && *value != '\0') {
    return snprintf(output, BOOT_CAP, "%s", value) > 0;
  }
  return false;
}

static bool state_path(uid_t uid, char output[PATH_CAP]) {
  int length = snprintf(output, PATH_CAP, "%s/%lu.state", state_root(),
                        (unsigned long)uid);
  return length > 0 && length < PATH_CAP;
}

static bool lock_path(uid_t uid, char output[PATH_CAP]) {
  int length = snprintf(output, PATH_CAP, "%s/%lu.lock", state_root(),
                        (unsigned long)uid);
  return length > 0 && length < PATH_CAP;
}

static void default_state(struct policy_state *state) {
  memset(state, 0, sizeof(*state));
  state->primary_required = true;
  snprintf(state->required_reason, sizeof(state->required_reason), "reboot");
}

static bool read_state(uid_t uid, struct policy_state *state) {
  default_state(state);
  char path[PATH_CAP];
  if (!state_path(uid, path)) return false;
  FILE *file = fopen(path, "r");
  if (file == NULL) return false;

  char line[256];
  while (fgets(line, sizeof(line), file) != NULL) {
    line[strcspn(line, "\r\n")] = '\0';
    if (strncmp(line, "boot_id=", 8) == 0)
      copy_field(state->boot_id, sizeof(state->boot_id), line + 8);
    else if (strncmp(line, "last_primary=", 13) == 0)
      state->last_primary = strtoll(line + 13, NULL, 10);
    else if (strncmp(line, "biometric_failures=", 19) == 0)
      state->biometric_failures = (unsigned int)strtoul(line + 19, NULL, 10);
    else if (strncmp(line, "primary_required=", 17) == 0)
      state->primary_required = strcmp(line + 17, "1") == 0;
    else if (strncmp(line, "required_reason=", 16) == 0 && safe_name(line + 16))
      copy_field(state->required_reason, sizeof(state->required_reason), line + 16);
  }
  fclose(file);
  return true;
}

static bool ensure_state_root(void) {
  const char *root = state_root();
  return mkdir(root, 0700) == 0 || errno == EEXIST;
}

static int acquire_state_lock(uid_t uid) {
  if (!ensure_state_root()) return -1;
  char path[PATH_CAP];
  if (!lock_path(uid, path)) return -1;
  int fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
  if (fd < 0) return -1;
  if (fchmod(fd, 0600) != 0) {
    close(fd);
    return -1;
  }
  while (flock(fd, LOCK_EX) < 0) {
    if (errno == EINTR) continue;
    close(fd);
    return -1;
  }
  return fd;
}

static bool write_state(uid_t uid, const struct policy_state *state) {
  if (!ensure_state_root()) return false;
  char path[PATH_CAP], temporary[PATH_CAP];
  if (!state_path(uid, path)) return false;
  int length = snprintf(temporary, sizeof(temporary), "%s.tmp.%ld", path,
                        (long)getpid());
  if (length <= 0 || (size_t)length >= sizeof(temporary)) return false;

  int descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0644);
  if (descriptor < 0) return false;
  if (fchmod(descriptor, 0644) != 0) {
    close(descriptor);
    unlink(temporary);
    return false;
  }
  FILE *file = fdopen(descriptor, "w");
  if (file == NULL) {
    close(descriptor);
    unlink(temporary);
    return false;
  }
  bool ok = fprintf(file,
                    "boot_id=%s\nlast_primary=%lld\nbiometric_failures=%u\n"
                    "primary_required=%d\nrequired_reason=%s\n",
                    state->boot_id, state->last_primary,
                    state->biometric_failures, state->primary_required ? 1 : 0,
                    state->required_reason) > 0;
  if (ok) ok = fflush(file) == 0 && fsync(descriptor) == 0;
  if (fclose(file) != 0) ok = false;
  if (ok) ok = rename(temporary, path) == 0;
  if (!ok) unlink(temporary);
  return ok;
}

static struct rattle_policy_state to_rattle_state(
    const struct policy_state *state, const char *current_boot) {
  uint8_t boot_matches =
      (state->boot_id[0] != '\0' && strcmp(state->boot_id, current_boot) == 0) ? 1 : 0;
  uint64_t lp = (state->last_primary > 0 && state->last_primary <= MAX_VALID_TIMESTAMP)
                    ? (uint64_t)state->last_primary
                    : 0;
  uint32_t fails = state->biometric_failures <= 1000 ? state->biometric_failures : 1000;
  uint8_t req = state->primary_required ? 1 : 0;
  return (struct rattle_policy_state){
      .boot_matches = boot_matches,
      .last_primary = lp,
      .biometric_failures = fails,
      .primary_required = req,
  };
}

static const char *eligibility(const struct policy_state *state,
                               const char *current_boot, long long now) {
  struct rattle_policy_state rs = to_rattle_state(state, current_boot);
  uint64_t now_u = (now > 0 && now <= MAX_VALID_TIMESTAMP) ? (uint64_t)now : 0;
  uint8_t code = rattle_auth_policy_eval(
      rs.boot_matches, rs.last_primary, rs.biometric_failures, rs.primary_required, now_u);
  switch (code) {
    case 0:
      return "allowed";
    case 1:
      return "reboot";
    case 2:
      return state->required_reason[0] == '\0' ? "policy" : state->required_reason;
    case 3:
      return "failures";
    default:
      return "timeout";
  }
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (argc != 2) {
    fail_json("usage", "Expected one policy command");
    return 64;
  }
  const char *command = argv[1];
  if (strcmp(command, "status") != 0 && strcmp(command, "primary-success") != 0 &&
      strcmp(command, "biometric-failure") != 0 &&
      strcmp(command, "enroll-change") != 0 &&
      strcmp(command, "security-change") != 0) {
    fail_json("usage", "Unknown policy command");
    return 64;
  }

  struct passwd *account = NULL;
  if (!actor(&account)) {
    fail_json("not-authorized", "No authorized account was found");
    return 77;
  }
  char boot_id[BOOT_CAP] = {0};
  if (!read_boot_id(boot_id)) {
    fail_json("boot-id", "The current boot identity is unavailable");
    return 1;
  }

  struct policy_state state;
  if (strcmp(command, "status") == 0) {
    read_state(account->pw_uid, &state);
    long long now = now_seconds();
    const char *reason = eligibility(&state, boot_id, now);
    long long remaining = 0;
    if (strcmp(reason, "allowed") == 0) {
      remaining = PRIMARY_TIMEOUT_SECONDS - (now - state.last_primary);
      if (remaining < 1) remaining = 1;
    }
    printf("{\"ok\":true,\"allowed\":%s,\"reason\":\"%s\","
           "\"failures\":%u,\"maxFailures\":%d,\"timeoutSeconds\":%lld,"
           "\"remainingSeconds\":%lld}\n",
           strcmp(reason, "allowed") == 0 ? "true" : "false", reason,
           state.biometric_failures, MAX_BIOMETRIC_FAILURES,
           PRIMARY_TIMEOUT_SECONDS, remaining);
    return 0;
  }

  int lock_fd = acquire_state_lock(account->pw_uid);
  if (lock_fd < 0) {
    fail_json("lock-failed", "Authentication policy lock could not be acquired");
    return 1;
  }

  read_state(account->pw_uid, &state);
  long long now = now_seconds();
  if (strcmp(command, "primary-success") == 0) {
    snprintf(state.boot_id, sizeof(state.boot_id), "%s", boot_id);
    state.last_primary = now;
    state.biometric_failures = 0;
    state.primary_required = false;
    snprintf(state.required_reason, sizeof(state.required_reason), "none");
  } else if (strcmp(command, "biometric-failure") == 0) {
    struct rattle_policy_state rs = to_rattle_state(&state, boot_id);
    struct rattle_policy_state next = rattle_auth_policy_on_failure(rs);
    state.biometric_failures = next.biometric_failures;
    if (next.primary_required != 0) {
      state.primary_required = true;
      snprintf(state.required_reason, sizeof(state.required_reason), "failures");
    }
  } else if (strcmp(command, "enroll-change") == 0) {
    struct rattle_policy_state rs = to_rattle_state(&state, boot_id);
    uint64_t now_u = (now > 0 && now <= MAX_VALID_TIMESTAMP) ? (uint64_t)now : 0;
    struct rattle_policy_state next = rattle_auth_policy_on_enroll_change(rs, now_u);
    if (next.primary_required == 0) {
      // Proved inside 180s grace window: preserve state without rewriting/renaming file!
      close(lock_fd);
      printf("{\"ok\":true}\n");
      return 0;
    }
    state.primary_required = true;
    snprintf(state.required_reason, sizeof(state.required_reason), "security-change");
  } else {
    struct rattle_policy_state rs = to_rattle_state(&state, boot_id);
    struct rattle_policy_state next = rattle_auth_policy_on_security_change(rs);
    state.primary_required = next.primary_required != 0;
    snprintf(state.required_reason, sizeof(state.required_reason), "security-change");
  }

  bool written = write_state(account->pw_uid, &state);
  close(lock_fd);
  if (!written) {
    fail_json("write-failed", "Authentication policy could not be persisted");
    return 1;
  }
  printf("{\"ok\":true}\n");
  return 0;
}
