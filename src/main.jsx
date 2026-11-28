import React from "react";
import { createRoot } from "react-dom/client";
import { StrictMode } from "react";
import { App } from "./App.jsx";
import { StoreProvider } from "./hooks/useStore.jsx";
import { initTheme } from "./hooks/useTheme.jsx";
import "./product/legacy-entry.css";
import "./product/product.css";
import "./product/legacy-theme.css";
import "./product/solo.css";
import { startUpdates } from "./updates/service.js";
import { demoSoloUrl, isDemo, isDemoEntry } from './demo/mode.js';

if (isDemo && !isDemoEntry(location, demoSoloUrl)) {
  document.getElementById('boot')?.remove();
  document.getElementById('root').textContent = 'Откройте демоверсию по адресу ' + demoSoloUrl;
  throw new Error('Demo origin required');
}

// Убираем splash с первого экрана сразу после первого кадра (как в готовой сборке).
requestAnimationFrame(() => {
  const boot = document.getElementById("boot");
  if (boot) boot.remove();
});

// Тема применяется до рендера React, чтобы не было белой вспышки.
initTheme();

createRoot(document.getElementById("root")).render(
  <StrictMode>
    <StoreProvider>
      <App />
    </StoreProvider>
  </StrictMode>,
);

// Service Worker регистрируется только в production-сборке: в dev-режиме его кеш
// мешал бы HMR. Пути относительные — работают и в корне, и в /phonebooks/.
if (import.meta.env.PROD && "serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    void startUpdates();
  });
}
