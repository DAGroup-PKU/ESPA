// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
const profiles = [
  {name:"DeepSeek-V4.1-Flash", size:"748B A16B", release:"1017", official:"FP8",
    detail:"552B 主干 + 196B Engram，预填充激活 8B，解码激活 16B"},
  {name:"DeepSeek-V4-Flash", size:"284B A13B", release:"0731", official:"FP4/FP8"},
  {name:"DeepSeek-V4-Pro", size:"1600B A49B", official:"MXFP4/MXFP8"},
  {name:"GLM-5.3-Flash", size:"320B A18B"},
  {name:"GLM-5.3", size:"753B A40B"},
  {name:"GLM-5.2", size:"753B"},
  {name:"Muse-Spark-Open", size:"816B A42B", official:"NVFP4"},
  {name:"Qwen3.8-Flash-Next", size:"176B A6B", detail:"125B 主干 + 51B 词嵌入，独立 MTP 模块另计 4B"},
];

const ftwPrecision = new Map([
  ["nvfp4", "NVFP4"], ["nvfp4_f32", "NVFP4"],
  ["deepseek_v41_nvfp4_rows_v1", "NVFP4"], ["deepseek_v41_mxfp4_rows_v1", "FP8"],
  ["muse_spark_mixed_native_v1", "NVFP4"],
]);

const precisionToken = /[-_ ](MLX[-_ ]\d+[-_ ]?bit|\d+[-_ ]?bit|\d+(?:\.\d+)?\s*bpw|NVFP4|MXFP[48]|BF16|FP(?:32|16|[468])|INT[48]|AWQ|(?:UD[-_])?I?Q[1-8](?:_(?:[0-9]|K|XXS|XS|XL|NL|S|M|L))*)(?=$|[-_ ])/gi;

function namedPrecision(token, family) {
  if (/bit$/i.test(token)) return token.replace(/^(mlx)[-_ ]/i, "MLX ").replace(/[-_ ]?bit$/i, "-bit");
  if (/bpw$/i.test(token)) return parseFloat(token).toFixed(2) + " bpw";
  const quant = token.toUpperCase();
  if (family === "DeepSeek-V4.1-Flash" && quant === "IQ2_XXS") return "2.00 bpw";
  if (family === "Qwen3.8-Flash-Next" && quant === "IQ3_S") return "3.50 bpw";
  return quant;
}

export function modelLabel(model) {
  const name = model?.name || model?.id || "";
  if (!name) return {text:"",detail:""};
  let display = name.replace(/^lumi:/i, "").replace(/\.gguf$/i, "");
  const stem = display.toLowerCase().replace(/[_ ]/g, "-");
  const profile = profiles.find(({name}) => stem === name.toLowerCase() || stem.startsWith(name.toLowerCase() + "-"));
  if (profile) {
    let suffix = display.slice(profile.name.length);
    if (profile.release) suffix = suffix.replace(new RegExp("^[-_ ]" + profile.release + "(?=$|[-_ ])"), "");
    display = profile.name + suffix;
  }
  const packaged = /[-_ ]FTW(?=$|[-_ ])/i.test(display);
  display = display.replace(/[-_ ]FTW(?=$|[-_ ])/gi, "");
  if (packaged) display = display.replace(/[-_ ](?:native|source|fixed)(?=$|[-_ ])/gi, "");

  const named = display.match(/[-_ ](\d+(?:\.\d+)?[BMT])(?:[-_ ]A(\d+(?:\.\d+)?B))?(?=$|[-_ ])/i);
  const size = named ? [named[1], named[2] && "A" + named[2]].filter(Boolean).join(" ").toUpperCase() : profile?.size;
  if (named) display = display.replace(named[0], "");

  const precisions = new Set();
  display = display.replace(precisionToken, (_, token) => {
    precisions.add(namedPrecision(token, profile?.name));
    return "";
  });
  if (/^MiniCPM-V-4[._]7-LES$/i.test(display)) {
    display = "MiniCPM-V-4.7";
    if (!precisions.size) precisions.add("Q3_K");
  }
  if (precisions.size) display = display.replace(/[-_ ](?:GSQ[-_ ]RCO|GGUF)(?=$|[-_ ])/gi, "");
  const detected = model.quantFormat === "ds_fp4" ? (profile?.name === "DeepSeek-V4-Pro" ? "MXFP4/MXFP8" : "FP4/FP8")
    : ftwPrecision.get(model.quantFormat);
  // A mixed GGUF layout alone does not identify the checkpoint's average bit width.
  const mixed = ["deepseek_v41_gguf_rows_v1", "qwen38_mixed_gguf_v1"].includes(model.quantFormat);
  const official = !model.quantFormat && display === profile?.name ? profile.official : undefined;
  const precision = detected || [...precisions].join("/") || (mixed ? "混合 GGUF" : official);
  return {text:[display, precision || "未标注", size || "未标注"].join(" | "),
    detail:[name, profile?.detail].filter(Boolean).join(" · ")};
}
