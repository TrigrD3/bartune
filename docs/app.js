(() => {
  const meta = document.querySelector('meta[name="color-scheme"]');
  const themeToggle = document.getElementById('theme-toggle');
  const darkMatcher = window.matchMedia('(prefers-color-scheme: dark)');

  function getSystemScheme() {
    return darkMatcher.matches ? 'dark' : 'light';
  }

  function getStoredScheme() {
    try {
      const value = localStorage.getItem('color-scheme');
      return value === 'light' || value === 'dark' ? value : null;
    } catch {
      return null;
    }
  }

  function applyScheme(scheme) {
    if (!meta) return;
    meta.content = scheme ?? 'light dark';
  }

  if (themeToggle) {
    themeToggle.addEventListener('click', () => {
      const currentRendered = getStoredScheme() ?? getSystemScheme();
      const target = currentRendered === 'dark' ? 'light' : 'dark';
      const system = getSystemScheme();

      if (target === system) {
        try {
          localStorage.removeItem('color-scheme');
        } catch {}
        applyScheme(null);
      } else {
        try {
          localStorage.setItem('color-scheme', target);
        } catch {}
        applyScheme(target);
      }
    });
  }

  window.addEventListener('storage', (event) => {
    if (event.key !== 'color-scheme') return;
    const value = event.newValue === 'light' || event.newValue === 'dark' ? event.newValue : null;
    applyScheme(value);
  });

  // Mobile menu disclosure
  const menuToggle = document.getElementById('menu-toggle');
  const mobileNav = document.getElementById('mobile-nav');
  if (menuToggle && mobileNav) {
    menuToggle.addEventListener('click', () => {
      const nextOpen = menuToggle.getAttribute('aria-expanded') !== 'true';
      menuToggle.setAttribute('aria-expanded', String(nextOpen));
      mobileNav.hidden = !nextOpen;
    });

    mobileNav.addEventListener('click', (event) => {
      if (event.target.closest('a')) {
        menuToggle.setAttribute('aria-expanded', 'false');
        mobileNav.hidden = true;
      }
    });

    document.addEventListener('keydown', (event) => {
      if (event.key === 'Escape' && !mobileNav.hidden) {
        menuToggle.setAttribute('aria-expanded', 'false');
        mobileNav.hidden = true;
        menuToggle.focus();
      }
    });
  }

  // Copy buttons using Invoker Commands with click fallback
  const timers = new WeakMap();
  let lastMessage = '';

  function report(button, ok) {
    const tip = button.nextElementSibling;
    if (!tip) return;
    clearTimeout(timers.get(button));
    button.removeAttribute('data-copied');
    button.removeAttribute('data-failed');
    let message = ok ? 'Copied' : 'Copy failed';
    if (message === lastMessage) message += '\u00A0';
    lastMessage = message;
    tip.textContent = '';
    void button.offsetWidth;
    button.setAttribute(ok ? 'data-copied' : 'data-failed', '');
    requestAnimationFrame(() => {
      tip.textContent = message;
    });
    timers.set(
      button,
      setTimeout(() => {
        button.removeAttribute('data-copied');
        button.removeAttribute('data-failed');
        tip.textContent = '';
      }, 2000)
    );
  }

  async function copy(button, target) {
    if (!target) return;
    const text = target.innerText.trim();
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
      report(button, true);
    } catch {
      report(button, false);
    }
  }

  if ('CommandEvent' in window) {
    document.addEventListener(
      'command',
      (event) => {
        if (event.command === '--copy') {
          copy(event.source, event.target);
        }
      },
      true
    );
  } else {
    document.addEventListener('click', (event) => {
      if (event.defaultPrevented) return;
      const button = event.target.closest('button[command="--copy"]');
      if (!button) return;
      const target = document.getElementById(button.getAttribute('commandfor'));
      if (target) copy(button, target);
    });
  }
})();
