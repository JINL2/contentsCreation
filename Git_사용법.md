# 🚀 Git 사용법 (초보자용)

## 작업 시작할 때 (필수!)
```bash
cd /Users/jinlee/Downloads/financeWebsite
git pull origin main
```

## 작업 끝났을 때 (필수!)
```bash
cd /Users/jinlee/Downloads/financeWebsite
./git_sync.sh
```

---

## 🛠 처음 한 번만 설정
```bash
cd /Users/jinlee/Downloads/financeWebsite
chmod +x git_sync.sh
```

---

## 💡 쉬운 사용법

### 방법 1: 터미널에서
1. 터미널 열기
2. 복사해서 붙여넣기:
   ```
   cd /Users/jinlee/Downloads/financeWebsite && ./git_sync.sh
   ```

### 방법 2: 더블클릭 (Mac)
1. git_sync.sh 파일 우클릭
2. "다음으로 열기" → "터미널"

---

## ⚠️ 문제 발생 시

### "Permission denied" 에러
```bash
chmod +x git_sync.sh
```

### "Conflict" 에러
```bash
git status
# 빨간색 파일 확인 후 Claude에게 물어보기
```

### 비밀번호 물어볼 때
- GitHub 비밀번호가 아닌 Personal Access Token 입력
- 한 번 입력하면 저장됨

---

## 📌 기억하기

1. **작업 시작 = Pull** (다운로드)
2. **작업 완료 = Push** (업로드)
3. **헷갈리면 = git_sync.sh 실행**

이 파일을 바탕화면에 저장하세요!