// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Exact 8 robot silhouettes & 11-color palette from DAPA-main NativeBotAvatar.swift

export const ROBOT_PALETTE = [
  { name: "white", label: "极简白", hex: "#FFFFFF" },
  { name: "violet", label: "行政紫", hex: "#A97EFE" },
  { name: "green", label: "翡翠绿", hex: "#00C972" },
  { name: "orange", label: "熔炉橙", hex: "#FF781C" },
  { name: "cyan", label: "赛博青", hex: "#1CC3B0" },
  { name: "blue", label: "钴海蓝", hex: "#2A92FE" },
  { name: "yellow", label: "琥珀金", hex: "#FFAF38" },
  { name: "brown", label: "焦糖棕", hex: "#A27952" },
  { name: "red", label: "绯红", hex: "#FF3E51" },
  { name: "magenta", label: "霓虹粉", hex: "#FF5EB1" },
  { name: "gray", label: "岩板银", hex: "#94A3B8" },
];

export const ROBOT_HEAD_PATHS = [
  "M46 9H54V20H72Q83 20 83 32V38H91V62H83V72Q83 82 72 82H28Q17 82 17 72V62H9V38H17V32Q17 20 28 20H46ZM42 85H58V91H42Z",
  "M28 17H72L86 31V67L72 83H28L14 67V31ZM4 36H11V63H4ZM89 36H96V63H89ZM39 7H61V14H39Z",
  "M22 26L32 17H68L78 26V75L67 84H33L22 75ZM9 32H18V68H9ZM82 32H91V68H82ZM45 5H55V14H45Z",
  "M20 24Q20 15 29 15H71Q80 15 80 24V36H90V65H80V76Q80 85 71 85H29Q20 85 20 76V65H10V36H20ZM34 5H42V12H34ZM58 5H66V12H58Z",
  "M50 13L80 24L88 49L80 75L65 85H35L20 75L12 49L20 24ZM46 2H54V11H46ZM4 40H9V60H4ZM91 40H96V60H91Z",
  "M16 29L31 15H69L84 29V71L69 85H31L16 71ZM4 31H12V69H4ZM88 31H96V69H88ZM28 5H37V12H28ZM63 5H72V12H63Z",
  "M25 18H75V27H84V72L72 84H28L16 72V27H25ZM5 41H12V61H5ZM88 41H95V61H88ZM44 4H56V14H44Z",
  "M30 16H70L83 29V40H91V64H83L73 83H27L17 64H9V40H17V29ZM25 4H34V13H25ZM66 4H75V13H66Z",
];

export function isPhotoAvatar(color) {
  return typeof color === "string" && /^data:image\/(?:png|jpeg|webp);base64,[A-Za-z0-9+/]+=*$/.test(color);
}

function hashSeed(id) {
  let h = 0;
  const str = String(id || "espa");
  for (let i = 0; i < str.length; i++) {
    h = (Math.imul(h, 31) + str.charCodeAt(i)) | 0;
  }
  return Math.abs(h);
}

export function resolveBotAppearance(id, color, avatarSet) {
  const seed = hashSeed(id);
  const raw = !color || isPhotoAvatar(color) ? "#FF781C" : color;
  const parts = raw.split("::shape_");
  const plated = parts.length === 1 && avatarSet === "rakazo";
  let shape;
  if (parts.length > 1 && /^\d+$/.test(parts[1])) {
    shape = Number(parts[1]) % 8;
  } else {
    const map = [0, 1, 2, 3, 4, 5, 6, 6, 2, 7];
    shape = plated ? seed % 8 : map[seed % 10];
  }
  const colorPart = (parts[0] || "#FF781C").toLowerCase();
  const matched = ROBOT_PALETTE.find(
    (p) => p.name === colorPart || p.hex.toLowerCase() === colorPart
  );
  const hex = matched ? matched.hex : /^#[0-9a-f]{6}$/i.test(colorPart) ? colorPart : "#FF781C";
  const r = parseInt(hex.slice(1, 3), 16);
  const g = parseInt(hex.slice(3, 5), 16);
  const b = parseInt(hex.slice(5, 7), 16);
  const brightness = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
  return { shape, plated, hex, brightness, seed };
}

export function renderBotAvatarHTML({ id = "bot", color = "#FF781C::shape_0", avatarSet = "organic", size = 30, working = false } = {}) {
  if (isPhotoAvatar(color)) {
    return `<span class="bot-avatar-wrap" style="width:${size}px;height:${size}px">
      <img src="${color}" alt="" width="${size}" height="${size}" style="width:${size}px;height:${size}px" />
      ${working ? '<span class="bot-working-ring"></span>' : ""}
    </span>`;
  }
  const ap = resolveBotAppearance(id, color, avatarSet);
  const eyeFill = ap.brightness < 0.43 ? "#FFFFFF" : "#101014";
  const eyeH = working ? 6.5 : 9;
  const eyeY = 49 - eyeH / 2;
  const headPath = ROBOT_HEAD_PATHS[ap.shape];
  const plateBg = ap.plated
    ? `<rect x="0.5" y="0.5" width="99" height="99" rx="23" fill="var(--surface-2)" stroke="var(--hairline)" stroke-width="1.5"/>`
    : "";
  const visor = ap.plated
    ? `<rect x="26" y="35" width="48" height="28" rx="8" fill="#000" fill-opacity="0.14"/>
       <rect x="38" y="69.5" width="24" height="3" rx="1.5" fill="#000" fill-opacity="0.28"/>`
    : "";

  return `<span class="bot-avatar-wrap" style="width:${size}px;height:${size}px">
    <svg viewBox="0 0 100 100" width="${size}" height="${size}" aria-hidden="true">
      ${plateBg}
      <path d="${headPath}" fill="${ap.hex}" stroke="rgba(0,0,0,0.12)" stroke-width="1.5"/>
      ${visor}
      <rect x="31" y="${eyeY}" width="12" height="${eyeH}" rx="${eyeH / 2}" fill="${eyeFill}"/>
      <rect x="57" y="${eyeY}" width="12" height="${eyeH}" rx="${eyeH / 2}" fill="${eyeFill}"/>
    </svg>
    ${working ? '<span class="bot-working-ring"></span>' : ""}
  </span>`;
}
