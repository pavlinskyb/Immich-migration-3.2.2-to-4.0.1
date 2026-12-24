# Immich-migration-3.2.2-to-4.0.1
Migrate Immich standard docker install from 3.2.2 to 4.0.1

EXPERIMENTAL USE AT YOUR OWN RISK!! ALWAYS BACK UP YOUR DATA!

Run it on the Docker host, not inside a container. Go to the folder that holds your docker-compose.yml and .env. The path below is only an example:

```bash
cd ~/immich-app
chmod +x immich-upgrade.sh
./immich-upgrade.sh check
```
If you see "Cannot talk to Docker", put sudo in front of the command. If check ends with "All checks passed", back up your photos folder (UPLOAD_LOCATION), then run ./immich-upgrade.sh upgrade.

It won't work as is if you installed Immich through:

Portainer, or an Unraid, TrueNAS or Synology app: these often keep the compose file and settings in their own storage.
Separate docker run commands: the script needs Docker Compose.
A database outside the Immich compose file: the script can't back that up.

Not sure which you have? Run this:

```bash
docker inspect immich_server --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}'
```
If it prints a path to a docker-compose.yml that exists on your host, with a .env beside it, you have the standard setup and that's the folder to use. If it prints nothing or a path you can't find, tell me how you installed Immich and I'll adapt the script.

it prints the path to the docker-compose.yml file there is also an  .env file in that directory

That's the standard setup, so the script will work as it is. Use the folder from that path.

1. Put the script in that folder and run the checks. Replace the example path with yours:

```bash
cd /path/to/your/immich-folder
chmod +x immich-upgrade.sh
./immich-upgrade.sh check
```
This doesn't touch Immich. It should end with "All checks passed". If it stops with an ERROR line, paste that here before going further.

2. Back up your photos. The script doesn't do this. To see where they are:

```bash
grep UPLOAD_LOCATION .env
```

A path starting with ./ is inside your Immich folder. Copy that whole folder to another drive.

3. Update the Immich app on your phones, if any still have v2.

4. Run the upgrade:

```bash
./immich-upgrade.sh upgrade
```

Type y when it asks. Immich will be offline while it backs up the database and migrates. When it works, the last lines include "Done: Immich is running v4.0.1". If it fails, it puts v3.2.2 back and ends with "Rolled back".

5. Check Immich straight away. Open some photos, try a search and look at People. Search may be slow or incomplete at first while the new machine learning models download. If something is wrong, run this before adding new photos:

```bash
./immich-upgrade.sh rollback
```
Keep the immich-upgrade-backups folder until you're happy with v4. It contains a copy of your database and your .env password, so keep it private.





