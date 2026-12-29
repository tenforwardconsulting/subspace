data "aws_iam_policy_document" "assume-role-policy" {
  count = length(var.delegated_access_account_id) > 0 ? 1 : 0
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = [var.delegated_access_account_id]
    }

    condition {
      test     = "Bool"
      variable = "aws:MultiFactorAuthPresent"
      values   = [true]
    }
  }
}

resource "aws_iam_role" "delegated_access" {
  count              = length(var.delegated_access_account_id) > 0 ? 1 : 0
  name               = "DelegatedAccess"
  description        = "Delegate access to third party (subspace)"
  assume_role_policy = data.aws_iam_policy_document.assume-role-policy[0].json
}

resource "aws_iam_role_policy_attachment" "delegated_access" {
  count      = length(var.delegated_access_account_id) > 0 ? 1 : 0
  role       = aws_iam_role.delegated_access[0].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
