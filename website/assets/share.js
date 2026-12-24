(() => {
  if (!navigator.share) return;
  document.querySelectorAll('[data-share-storycam]').forEach((button) => {
    button.hidden = false;
    button.addEventListener('click', async () => {
      try {
        await navigator.share({
          title: 'StoryCam: Front & Back Camera',
          text: 'Record front and back cameras at once, with on-device captions in Russian and English.',
          url: button.dataset.shareStorycam,
        });
      } catch {
        // The share sheet was dismissed; nothing to do.
      }
    });
  });
})();
