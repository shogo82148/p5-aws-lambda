# Durable function example

Deploy `handler.pl` with the Perl runtime layer, set the handler to `handler.handle`,
and enable the durable configuration of the function.
The execution role needs `lambda:CheckpointDurableExecution` and `lambda:GetDurableExecutionState`
(the `AWSLambdaBasicDurableExecutionRolePolicy` managed policy).
