(() => {
  const buttons = document.querySelectorAll('[data-install-prompt]');
  if (!buttons.length) return;

  let deferredPrompt = null;

  const hideButtons = () => buttons.forEach((button) => { button.hidden = true; });

  window.addEventListener('beforeinstallprompt', (event) => {
    event.preventDefault();
    deferredPrompt = event;
    buttons.forEach((button) => { button.hidden = false; });
  });

  buttons.forEach((button) => {
    button.addEventListener('click', async () => {
      if (!deferredPrompt) return;
      const event = deferredPrompt;
      deferredPrompt = null;
      hideButtons();
      try {
        await event.prompt();
        await event.userChoice;
      } catch {
        // The prompt was dismissed or is no longer available.
      }
    });
  });

  window.addEventListener('appinstalled', () => {
    deferredPrompt = null;
    hideButtons();
  });
})();
