// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
const imageTypes = new Set(["image/png", "image/jpeg", "image/webp"]);
const jpegBudget = 112000;

function dataURL(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => reject(new Error("无法读取图片"));
    reader.readAsDataURL(blob);
  });
}

export async function prepareImage(file, managed) {
  if (!imageTypes.has(file.type)) throw new Error("请选择 PNG、JPEG 或 WebP 图片");
  if (!managed) return dataURL(file);
  const bitmap = await createImageBitmap(file);
  try {
    if (file.type === "image/jpeg" && file.size <= jpegBudget && Math.max(bitmap.width, bitmap.height) <= 2048) {
      return await dataURL(file);
    }
    const canvas = document.createElement("canvas");
    let scale = Math.min(1, 2048 / Math.max(bitmap.width, bitmap.height));
    for (;;) {
      canvas.width = Math.max(1, Math.round(bitmap.width * scale));
      canvas.height = Math.max(1, Math.round(bitmap.height * scale));
      const ctx = canvas.getContext("2d");
      ctx.fillStyle = "white";
      ctx.fillRect(0, 0, canvas.width, canvas.height);
      ctx.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
      const jpeg = await new Promise(resolve => canvas.toBlob(resolve, "image/jpeg", 0.85));
      if (!jpeg) throw new Error("无法转换图片");
      if (jpeg.size <= jpegBudget) return await dataURL(jpeg);
      scale *= Math.min(0.85, Math.sqrt(jpegBudget / jpeg.size));
    }
  } finally {
    bitmap.close();
  }
}
