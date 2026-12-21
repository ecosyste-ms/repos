-- Stage 1 of 4. Run each stage with clickhouse-client --database repos_peerdb
-- --param_scratch=repos_scratch --param_serving=repos --param_revision=<sha256 of the four files> --multiquery.
-- Use a dedicated empty scratch database outside the app's grants.
SELECT throwIf(currentDatabase() IN ({scratch:String}, {serving:String}) OR {scratch:String} = {serving:String},
               'Mirror, scratch and serving databases must be separate');
SELECT throwIf(count() > 0, 'Scratch database must be empty') FROM system.tables WHERE database = {scratch:String};

CREATE TABLE {scratch:Identifier}.dependencies CLONE AS dependencies;
CREATE TABLE {scratch:Identifier}.manifests CLONE AS manifests;
CREATE TABLE {scratch:Identifier}.repositories CLONE AS repositories;

-- Later stages check this row, so a resumed build only continues with the
-- same SQL and the same clones. The serving UUID shows whether a build has
-- been published since.
CREATE TABLE {scratch:Identifier}.build ENGINE = TinyLog AS
SELECT {revision:String} AS revision, now() AS cloned_at, {serving:String} AS serving_database,
       (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'dependencies') AS dependencies,
       (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'manifests') AS manifests,
       (SELECT uuid FROM system.tables WHERE database = {scratch:String} AND name = 'repositories') AS repositories,
       (SELECT if(count() = 0, toUUID('00000000-0000-0000-0000-000000000000'), any(uuid)) FROM system.tables
        WHERE database = {serving:String} AND name = 'dependent_repositories') AS serving;
