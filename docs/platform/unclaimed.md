# Spec: what nobody claims any more

Status: **agreed.** Built for buckets: the mark, and claims that come back (step 1). The job isn't built, so until then [a person removes them](data-deletion.md#removing-a-bucket-nobody-claims).

## The rule
**For everything that holds data: take away the reference and the access at once, and clean up later, on one schedule.**

A claim points at data and never owns it. So removing a claim, a service or a tenant deletes nothing by itself, and a new kind of claim can't choose otherwise.

| | At once, when the last claim goes | On the schedule |
| --- | --- | --- |
| **Bucket** | The service's right to use it | Its files expire, then the bucket goes |
| **Secret** | The right to read it, and the copy in the cluster | **Nothing,** unless its owner [asks for it](#secrets-stay) |
| **Database,** once there is one | Its user and its way in over the network | A last backup, then the database |
| **Queue or stream,** once there is one | The right to send and receive | What is still in it, then the queue |
| **Backups** of any of these | Nobody but the platform team can read them | They go last, one round after what they are a copy of |

**Not covered:** logs, metrics and traces, which expire by age, and what holds no data, such as roles and network rules. Those go at once.

## Secrets stay
**A secret is never cleaned up by itself.** It costs nothing to keep, it is tedious to enter again, and people often want it back at once.
- **The claim comes back:** so does the access, and the value is still there.
- **A wrong value was entered:** OpenBao keeps the last 10 versions, so nothing is lost by entering a new one.
- **An owner wants it gone:** they put `delete: true` in the claim. The access ends, and it goes on the same schedule as other data, all versions with it. Until then, taking the line out stops it.
- **A password that leaked** is not a case for this. It has to be replaced where it is used, at once. Deleting our copy doesn't make it stop working.

**Owners can enter a value but never read one. That is by design,** so a stolen sign-in can't collect passwords, and it stays. It also means they can't go back to an earlier version themselves, as OpenBao does that by reading it. A line in
the claim, such as `version: 4`, lets them choose one: a normal change with a review, and nobody sees the value.

## How it works, with a bucket as the example

| Step | What happens |
| --- | --- |
| **1. The last claim goes** | The access ends at once. The bucket stays, with its safety settings. Its file in git gets a mark: unclaimed. Whose it was is in it already, and since when is in git |
| **2. A claim comes back** | The mark goes. Nothing has to be repaired, and every file is there |
| **3. The job runs** | It lists what is unclaimed, how much is in it, and what is past its waiting time. Those get a rule that expires everything in them |
| **4. The cloud** | Expires the files by itself, old versions too. That takes a day or more |
| **5. A later run** | Finds the bucket empty and takes its file out of git, so the hub forgets it. The job then deletes the bucket itself, which storage only allows for an empty one. The hub can't |

## When

| | Production | Everywhere else |
| --- | --- | --- |
| **Waits after the last claim** | 14 days | 24 hours |
| **The job runs** | The second and fourth Wednesday of the month | Tuesday, Wednesday and Thursday |
| **Who approves** | The platform team, for each list | Nobody |
| **Files start to expire after** | 2 to 5 weeks | 1 to 6 days |
| **The bucket itself goes** | One run later | One run later |

- **Only in working hours, in the middle of the week.** It starts at 10:00, in the time zone of the platform team, which is set in one place. So people are there when something goes wrong, and the next day too.
- **Nothing new starts after 15:00.** A run that was held up, or an approval that comes late, waits for the next date.
- **In production the list comes a week earlier,** on the first and third Wednesday. That is the time to object or approve. Without an approval nothing happens, and it is on the next list.
- **A claim removed by mistake on a Friday** is safe until Tuesday, in development too.
- **A timer can't say "second Wednesday".** So the job starts every Wednesday, and does nothing when the date isn't from 8 to 14 or from 22 to 28.

## What keeps it safe
- **Only the job may clean up.** It is a fourth role next to [plan, apply and use](crossplane-rights.md), and works only on what is marked and past its waiting time. `apply` never sets such a rule on a bucket that exists.
- **The mark comes from the render, the date from git.** A tenant can't set either.
- **It always shows its list first,** as a pull request in production. Outside production the list is kept with the run.
- **It stops when something looks wrong:** more than 5 new ones at once, or more than a tenth of all buckets. One broken render could drop every claim, and a day later that would be real. A person then looks.
- **It never touches a secret** that nobody asked to delete, even without a claim.
- **It checks again just before it acts,** in git and on the hub. A claim that came back a minute ago counts.
- **A lock on a tenant, region or cluster** [stops it too](locks.md).
- **Owners hear about it** when the wait starts, and in production again when they are on the list.
- **Whatever must be kept for longer,** by law or in a dispute, gets a line in git that says so, and why. The job leaves it alone.

## What it replaces
Before, removing a claim on a full bucket made the deletion fail, and a person emptied it. No file was lost that way either, but the bucket hung half deleted, and giving it back took a command.

## Tests
Each has to fail before the change, and each kind of claim with data has to pass them.
- The claim goes: the file, the bucket and its safety settings stay, and the access doesn't. The claim comes back: the same bucket, with nothing done by hand.
- On any other day, or outside working hours, the job does nothing. Before the waiting time nothing is touched. After it, only that bucket.
- A claim that comes back between the list and the cleanup stops it.
- A render that drops every claim cleans up nothing.
- The job can't touch a bucket that is in use, whatever its list says.
- A secret without a claim is still there after every run. One marked for deletion goes on its date, and not when the mark is taken out before.

## In steps
1. The mark, and claims that come back. **Built,** and tried on the AWS emulator.
2. The job as a dry run: only the list.
3. Outside production, for real, with its own role.
4. Production, with the approval, once there is a real cloud.

## To find out first
- **Where the job runs.** It needs git and the hub. A job on the hub works without GitHub, but then the hub may write to git, which it can't today.
- **Self-hosted storage:** whether it expires files by rule. If not, the job has to delete them itself there.
- **Databases and queues** have no such rule, so there the job removes them itself. Each kind of claim says how in its [form](claims.md#the-form), and its removal check has to show it.
