(function () {
  var csrfToken = document
    .querySelector("meta[name='csrf-token']")
    .getAttribute("content");

  var liveSocket = new window.LiveView.LiveSocket(
    "/live",
    window.Phoenix.Socket,
    {
      longPollFallbackMs: 2500,
      params: { _csrf_token: csrfToken }
    }
  );

  liveSocket.connect();
  window.liveSocket = liveSocket;
})();
