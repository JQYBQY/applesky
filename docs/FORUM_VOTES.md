# Forum votes

AppleSky uses Bluesky likes for upvotes and public social.coves.feed.vote records with direction down for downvotes. Votes on Bluesky threads refer to the original post. The PDS assigns the TID. A switch uses one applyWrites transaction. Undo removes the current account's matching records by key.

The app uses Constellation to find public vote references and Slingshot to check each record's subject and direction. The latest valid record per other account counts once. The viewer's own repository supplies their vote. Shared counts can lag. AppleSky does not publish, migrate, count or delete old custom records. Stored private ranking preferences remain private.
