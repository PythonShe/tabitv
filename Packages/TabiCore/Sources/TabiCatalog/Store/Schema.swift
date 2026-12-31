import Foundation
import GRDB

enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("1") { db in
            try db.execute(sql: """
            CREATE TABLE source (
                id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, name TEXT NOT NULL, url TEXT NOT NULL,
                username TEXT, password TEXT, bookmark BLOB, customGuideURL TEXT, guideURLs TEXT NOT NULL DEFAULT '[]',
                timeZone TEXT, generation INTEGER NOT NULL DEFAULT 0, refreshedAt INTEGER, guideRefreshedAt INTEGER, problem TEXT
            );
            CREATE TABLE channelGroup (
                id INTEGER PRIMARY KEY AUTOINCREMENT, sourceID INTEGER NOT NULL REFERENCES source ON DELETE CASCADE,
                name TEXT NOT NULL, position INTEGER NOT NULL, UNIQUE (sourceID, name)
            );
            CREATE TABLE guideChannel (
                id INTEGER PRIMARY KEY AUTOINCREMENT, sourceID INTEGER NOT NULL REFERENCES source ON DELETE CASCADE,
                key TEXT NOT NULL, names TEXT NOT NULL, icon TEXT, seenAt INTEGER NOT NULL DEFAULT 0, UNIQUE (sourceID, key)
            );
            -- `key` survives a refresh even when the address changes, so
            -- favorites and history stay with their channel.
            CREATE TABLE channel (
                id INTEGER PRIMARY KEY AUTOINCREMENT, sourceID INTEGER NOT NULL REFERENCES source ON DELETE CASCADE,
                key TEXT NOT NULL, groupID INTEGER REFERENCES channelGroup ON DELETE SET NULL, name TEXT NOT NULL,
                fold TEXT NOT NULL, reading TEXT, url TEXT NOT NULL, headers TEXT, listNumber INTEGER, remoteNumber INTEGER,
                logo TEXT, guideKey TEXT, guideName TEXT, guideShift REAL NOT NULL DEFAULT 0, catchup TEXT,
                isRadio INTEGER NOT NULL DEFAULT 0, isProtected INTEGER NOT NULL DEFAULT 0, position INTEGER NOT NULL,
                generation INTEGER NOT NULL, isMissing INTEGER NOT NULL DEFAULT 0,
                guideChannelID INTEGER REFERENCES guideChannel ON DELETE SET NULL,
                favoriteAt INTEGER, watchedAt INTEGER, UNIQUE (sourceID, key)
            );
            CREATE INDEX channelByGroup ON channel (groupID, position);
            CREATE INDEX channelByPosition ON channel (sourceID, position);
            CREATE INDEX channelByFavorite ON channel (favoriteAt) WHERE favoriteAt IS NOT NULL;
            CREATE INDEX channelByWatched ON channel (watchedAt) WHERE watchedAt IS NOT NULL;
            CREATE INDEX channelByGuide ON channel (guideChannelID);
            CREATE TABLE programme (
                guideChannelID INTEGER NOT NULL REFERENCES guideChannel ON DELETE CASCADE,
                start INTEGER NOT NULL, stop INTEGER NOT NULL, isOpen INTEGER NOT NULL DEFAULT 0,
                title TEXT NOT NULL, fold TEXT NOT NULL, subtitle TEXT, summary TEXT, genre INTEGER, marks INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (guideChannelID, start)
            ) WITHOUT ROWID;
            CREATE TABLE movie (
                id INTEGER PRIMARY KEY AUTOINCREMENT, sourceID INTEGER NOT NULL REFERENCES source ON DELETE CASCADE,
                key TEXT NOT NULL, name TEXT NOT NULL, fold TEXT NOT NULL, reading TEXT, url TEXT NOT NULL, headers TEXT,
                category TEXT, poster TEXT, position INTEGER NOT NULL, generation INTEGER NOT NULL,
                resume REAL NOT NULL DEFAULT 0, duration REAL, isWatched INTEGER NOT NULL DEFAULT 0, watchedAt INTEGER,
                UNIQUE (sourceID, key)
            );
            CREATE INDEX movieByPosition ON movie (sourceID, position);
            CREATE INDEX movieByCategory ON movie (category, position);
            CREATE TABLE series (
                id INTEGER PRIMARY KEY AUTOINCREMENT, sourceID INTEGER NOT NULL REFERENCES source ON DELETE CASCADE,
                key TEXT NOT NULL, name TEXT NOT NULL, fold TEXT NOT NULL, reading TEXT, category TEXT, poster TEXT, summary TEXT,
                position INTEGER NOT NULL, generation INTEGER NOT NULL, episodesAt INTEGER, UNIQUE (sourceID, key)
            );
            CREATE INDEX seriesByPosition ON series (sourceID, position);
            CREATE INDEX seriesByCategory ON series (category, position);
            CREATE TABLE episode (
                id INTEGER PRIMARY KEY AUTOINCREMENT, seriesID INTEGER NOT NULL REFERENCES series ON DELETE CASCADE,
                key TEXT NOT NULL, season INTEGER NOT NULL, number INTEGER NOT NULL, title TEXT NOT NULL, summary TEXT, url TEXT NOT NULL, headers TEXT,
                generation INTEGER NOT NULL, resume REAL NOT NULL DEFAULT 0, duration REAL, isWatched INTEGER NOT NULL DEFAULT 0, watchedAt INTEGER,
                UNIQUE (seriesID, key)
            );
            CREATE INDEX episodeByOrder ON episode (seriesID, season, number);
            """)
        }
        return migrator
    }
}
