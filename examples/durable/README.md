# Durable function example

Deploy `handler.pl` with the Perl runtime layer, set the handler to `handler.handle`,
and enable the durable configuration of the function.
The runtime layer must include `AWS::Lambda::DurableExecution`.
The prebuilt layers of p5-aws-lambda 0.11.2 and older don't include it,
so use a layer released after 0.11.2, or build your own layer from this repository.
The execution role needs `lambda:CheckpointDurableExecution` and `lambda:GetDurableExecutionState`
(the `AWSLambdaBasicDurableExecutionRolePolicy` managed policy).
