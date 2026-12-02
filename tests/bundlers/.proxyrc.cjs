// Parcel's dev server (`parcel serve`): cross-origin isolation, for the
// threaded module's SharedArrayBuffer.
module.exports = function (app) {
  app.use((request, response, next) => {
    response.setHeader('Cross-Origin-Opener-Policy', 'same-origin')
    response.setHeader('Cross-Origin-Embedder-Policy', 'require-corp')
    next()
  })
}
