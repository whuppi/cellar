/// The metadata name that carries an object's etag through a drain of the old
/// layout. Its value is the etag the object had before the drain, which the
/// upgrade reports as the object's etag until the application changes the
/// object, since an etag changes only with a change the application makes.
const String metaCarriedEtag = 'cellar.carriedEtag';
