# Teamable dev stack

[![CI](https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-dev-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-dev-stack/actions/workflows/ci.yml)
[![Deploy to VM](https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-dev-stack/actions/workflows/deploy.yml/badge.svg)](https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-dev-stack/actions/workflows/deploy.yml)

Teamable frontend, Teamable backend, the team generation (algorithms) and an own Moodle 4.5 in one Docker Compose project. The same stack runs locally and on the development VM at the HTWG; only `.env` differs.

Documentation (in the [documentation repository](https://github.com/Teamprojekt-MSI-BIT-SS26/documentation)):

- [Local setup with Docker](https://teamprojekt-msi-bit-ss26.github.io/documentation/umsetzung/Deployment/local-docker-setup/): local setup, how the stack works, local troubleshooting
- [VM: Set up](https://teamprojekt-msi-bit-ss26.github.io/documentation/umsetzung/Deployment/vm-setup/): step-by-step setup and operation of the dev VM (`.env`, TLS, host nginx, Moodle, LTI registration)
- [VM: Deployment](https://teamprojekt-msi-bit-ss26.github.io/documentation/umsetzung/Deployment/vm-deployment/): started by hand under Actions → Deploy to VM → Run workflow, `deploy.sh` updates the VM to the latest commit of all four repositories via a self-hosted runner, with a health check and rollback. A failed deployment opens an issue with the label `deployment-failed`
- [CI and branch protection](https://teamprojekt-msi-bit-ss26.github.io/documentation/umsetzung/Deployment/ci/): the check `ci` (compose file, ShellCheck) must be green before a merge to `main`, in all four repositories

## Quick start (local)

```bash
git clone https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-dev-stack.git
cd teamable-dev-stack
git clone https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-backend.git
git clone https://github.com/Teamprojekt-MSI-BIT-SS26/teamable-frontend.git
git clone https://github.com/Teamprojekt-MSI-BIT-SS26/algorithms.git
cp .env.example .env
docker compose up -d --build
```

Teamable: <http://teamable.localhost:8080>, Moodle: <http://moodle.localhost:8008>. Moodle installation and LTI registration: see the documentation.

## Test data

`test-data/` holds invented data only: 15 students and a teacher for Moodle, and two attributes per student for Teamable (Moodle does not deliver attributes).

1. Create the course `Kurs1` (short name) in Moodle.
2. Set a password for the test accounts. The copy is ignored by git:

    ```bash
    sed 's/<password>/a-password-of-your-choice/' test-data/moodle-users.csv > test-data/moodle-users.local.csv
    ```

    Characters with a meaning in `sed` (`/`, `&`, `\`) and commas are not possible in the password. Moodle's password policy applies.

3. Upload `moodle-users.local.csv` in Moodle (*Upload users*, delimiter `,`, UTF-8). If some of the users already exist, choose the upload type *Add new and update existing users*.
4. Start Teamable from the course and click **Import students**.
5. Add the attributes. The command can be repeated; it resets these two attributes of the listed students:

    ```bash
    docker compose exec web python /test-data/seed_attributes.py
    ```

    Another course: `--course <name>`, or `--course-id <id>` if several courses have the same name.
6. Click **Generate teams** without selecting a grade attribute: Teamable then uses all attributes of the course.
