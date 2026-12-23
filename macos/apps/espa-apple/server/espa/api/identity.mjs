// SPDX-License-Identifier: MIT
export const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;
export const identifier = (v) => typeof v === "string" && v.length > 0 && v.length <= 256 && !/[\x00-\x1f]/.test(v);
