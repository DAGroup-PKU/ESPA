// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { constants, closeSync, fstatSync, lstatSync, openSync } from "node:fs";

export function openRegularFile(path) {
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  if (process.platform !== "win32") return fd;
  try {
    // Windows has no O_NOFOLLOW. Compare the leaf and open handle before reading.
    const name = lstatSync(path, { bigint: true });
    const file = fstatSync(fd, { bigint: true });
    if (!name.isFile() || name.ino !== file.ino || name.dev !== file.dev)
      throw Object.assign(new Error("Expected a regular workspace file"), { code: "ELOOP" });
    return fd;
  } catch (error) {
    closeSync(fd);
    throw error;
  }
}
