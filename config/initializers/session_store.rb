# Be sure to restart your server when you modify this file.
#
# A session used to last as long as the browser kept its cookie, which for a
# browser that restores its tabs is indefinitely. Sessions here are the cookie
# itself (there is no server-side record to delete), so the expiry is the only
# thing that ever ends one that nobody logged out of. Sliding: every request
# re-issues the cookie, so this is two weeks of *inactivity*, not two weeks
# since login. Rails seals the expiry inside the encrypted cookie, so a copied
# cookie can't outlive it by having its browser-side expiry ignored.
#
# Same key Rails derives by default, so existing sessions aren't dropped by
# this file appearing.
Rails.application.config.session_store :cookie_store,
  key: "_steelyard_session",
  expire_after: 14.days
