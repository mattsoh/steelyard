// Everything these pages keep in localStorage -- an organization's cached
// transaction rows (streaming.js), an unsaved match tray, saved filters --
// belongs to whoever was signed in when it was written. The keys are per
// organization, not per person, so without this the next person to sign in at
// the same browser would be handed the previous one's tray, and their cached
// rows would sit there readable by anyone who opened devtools.
//
// Logging out clears it from the server side (a Clear-Site-Data header), but
// that only covers a logout somebody chose. A session that simply expired, or
// a browser that ignores the header, leaves the data behind -- so the first
// thing every page does, before any other script reads storage, is check whose
// it is and throw it away if it isn't the current user's.
//
// The same person signing back in after an expired session keeps everything,
// which is what lets an in-progress match survive a re-login.
(function () {
  var OWNER_KEY = "steelyard.owner";
  var PREFIX = "steelyard.";
  var me = String(window.STEELYARD_USER_ID);

  try {
    if (localStorage.getItem(OWNER_KEY) === me) return;

    var stale = [];
    for (var i = 0; i < localStorage.length; i++) {
      var key = localStorage.key(i);
      if (key && key.indexOf(PREFIX) === 0) stale.push(key);
    }
    stale.forEach(function (key) { localStorage.removeItem(key); });
    localStorage.setItem(OWNER_KEY, me);
  } catch (e) {
    // Storage unavailable (private mode, blocked): nothing is cached, so
    // there is nothing to protect.
  }
})();
