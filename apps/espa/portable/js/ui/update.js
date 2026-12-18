// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
const rendered = new WeakMap();

export function updatePart(element, html, scrollSelector) {
  if (rendered.get(element) === html) return;
  const old = scrollSelector && element.querySelector(scrollSelector);
  const top = old?.scrollTop;
  element.innerHTML = html;
  rendered.set(element, html);
  if (top) {
    const scroll = element.querySelector(scrollSelector);
    if (scroll) scroll.scrollTop = top;
  }
}
