// 鎖の短いリンク。https://fxd.nemut.ai/c/<payload>
//
// payload は /?p=… と同じ JSON（UTF-8）を raw DEFLATE で縮めて base64url（= なし）にしたもの。
// /?p=… は 4,000 字を超えることがあり、Discord（1 通 2,000 字）に貼れない。縮めると、アプリの同梱
// プリセットは全部 800 字に収まる。
//
// **開くときは /?p=… へ戻して 302 する。**短いリンクを知らない版のアプリでも、転送の先で開く
// （fxd から effectdeck へは別のドメインへの移動なので、Universal Link が立つ。iPhone の Safari で確かめた）。
// AASA に /c/ を足すと、知らない版のアプリが開くだけ開いて何もしなくなる。足すのは古い版が残っていない頃になってから。
//
// アプリで作るのは ETFXDLink.chainURL。上限（64 KB）と字の決まりは /j と同じ（fxd.js）。

import { decodeFXD } from "./fxd.js";

// payload から ?p= の値を作る。読めなければ throw。
export async function longParam(payload) {
  const text = await decodeFXD(payload);
  const json = JSON.parse(text);
  if (!Array.isArray(json) && !Array.isArray(json?.pipeline)) throw new Error("short: not a chain");
  let bin = "";
  for (const b of new TextEncoder().encode(text)) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "%2B");
}

// 貼られた字から短いリンクを作る。長いリンクが無ければ throw。
//
// **この関数は /short のページに文字列として埋め込まれる**（worker.js が toString() で貼る）。
// 外の変数や import を参照しないこと。
export async function shortenLink(text) {
  // 折り返して貼られたものは、間の改行や空白を詰めてからもう一度読む。
  for (const s of [text, text.replace(/\s+/g, "")]) {
    const short = /https:\/\/fxd\.nemut\.ai\/c\/[A-Za-z0-9_-]+/.exec(s);
    if (short) return short[0];
    const found = /[?&]p=([A-Za-z0-9+/=_%-]+)/.exec(s);
    if (!found) continue;
    try {
      const b64 = decodeURIComponent(found[1]).replace(/-/g, "+").replace(/_/g, "/");
      const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
      if (bytes.length > 64 * 1024) continue;
      const json = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
      if (!Array.isArray(json) && !Array.isArray(json?.pipeline)) continue;
      const packed = new Uint8Array(await new Response(
        new Blob([bytes]).stream().pipeThrough(new CompressionStream("deflate-raw"))).arrayBuffer());
      let bin = "";
      for (const b of packed) bin += String.fromCharCode(b);
      return "https://fxd.nemut.ai/c/" +
        btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    } catch {
      // 次の読み方へ。
    }
  }
  throw new Error("short: no chain link");
}
