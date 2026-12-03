package store

import (
	"time"
)

// RunnerOutput is one file a runner task's turn left in outputs/: kept in S3
// (S3Key) when the hub has a bucket, else here (Content, base64).
type RunnerOutput struct {
	ID      int64
	TaskID  int64
	Turn    int
	Path    string
	Size    int64
	S3Key   string
	Content string // base64; "" when in S3
	Created time.Time
}

// AddRunnerOutputs records a turn's outputs.
func (s *Store) AddRunnerOutputs(outs []RunnerOutput, now time.Time) error {
	if len(outs) == 0 {
		return nil
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, o := range outs {
		if _, err := tx.Exec(`INSERT INTO runner_task_outputs (task_id, turn, path, size, s3_key, content, created) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			o.TaskID, o.Turn, o.Path, o.Size, o.S3Key, o.Content, svcTime(now)); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// RunnerOutputs is a task's outputs, newest turn first, without their content.
func (s *Store) RunnerOutputs(taskID int64) ([]RunnerOutput, error) {
	rows, err := s.write.Query(`SELECT id, task_id, turn, path, size, s3_key, created FROM runner_task_outputs WHERE task_id = ?
		ORDER BY turn DESC, id`, taskID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RunnerOutput
	for rows.Next() {
		var o RunnerOutput
		var created string
		if err := rows.Scan(&o.ID, &o.TaskID, &o.Turn, &o.Path, &o.Size, &o.S3Key, &created); err != nil {
			return nil, err
		}
		if t := svcTimeRead(created); t != nil {
			o.Created = *t
		}
		out = append(out, o)
	}
	return out, rows.Err()
}

// RunnerOutput reads one output of task taskID, content included.
func (s *Store) RunnerOutput(taskID, id int64) (RunnerOutput, error) {
	var o RunnerOutput
	var created string
	err := s.write.QueryRow(`SELECT id, task_id, turn, path, size, s3_key, content, created FROM runner_task_outputs WHERE task_id = ? AND id = ?`,
		taskID, id).Scan(&o.ID, &o.TaskID, &o.Turn, &o.Path, &o.Size, &o.S3Key, &o.Content, &created)
	if t := svcTimeRead(created); t != nil {
		o.Created = *t
	}
	return o, err
}

// DropRunnerOutputs forgets outputs recorded before before (S3's own lifecycle
// rule removes the objects); how many rows went.
func (s *Store) DropRunnerOutputs(before time.Time) (int64, error) {
	res, err := s.write.Exec(`DELETE FROM runner_task_outputs WHERE created < ?`, svcTime(before))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}
